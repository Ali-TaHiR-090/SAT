import Foundation
import Network
import SATCore

// SAT FUSE helper entry point (`satfs`).
// Modes:
//   satfs --mount          Reads one JSON SatfsConfig line from stdin, connects/authenticates, mounts, serves.
//   satfs --unmount <path> Unmounts the volume at <path> via unmount(2) and exits.

let args = CommandLine.arguments

if args.contains("--unmount") {
    guard let idx = args.firstIndex(of: "--unmount"), idx + 1 < args.count else {
        FileHandle.standardError.write(Data("Usage: satfs --unmount <mountpoint>\n".utf8))
        exit(2)
    }
    let target = args[idx + 1]
    let rc = sat_fuse_unmount_path(target, 0)
    if rc == 0 {
        print("Unmounted \(target)")
        exit(0)
    } else {
        // Try force as secondary step if clean unmount reported EBUSY (still better than an orphan mount)
        let rc2 = sat_fuse_unmount_path(target, 1)
        if rc2 == 0 {
            print("Force-unmounted \(target)")
            exit(0)
        }
        FileHandle.standardError.write(Data("unmount failed for \(target): errno \(rc) / \(rc2)\n".utf8))
        exit(Int32(rc))
    }
}

let out = JsonLineOutput()
let errOut = FileHandle.standardError

func logErr(_ message: String) {
    if let data = ("[satfs] " + message + "\n").data(using: .utf8) {
        try? errOut.write(contentsOf: data)
    }
}

guard args.contains("--mount") else {
    out.send(["type": "error", "message": "SAT satfs must be run with --mount (by SAT.app) or --unmount <path>"])
    exit(2)
}

// Read initial JSON config from first line of stdin (keeps keys off command-line argv / `ps` output)
var configBuffer = Data()
let stdinHandle = FileHandle.standardInput
while true {
    let chunk = stdinHandle.readData(ofLength: 1)
    if chunk.isEmpty {
        out.send(["type": "error", "message": "No config received on stdin"])
        exit(2)
    }
    if chunk[0] == 0x0A { break }
    configBuffer.append(chunk)
    if configBuffer.count > 65_536 {
        out.send(["type": "error", "message": "Config line too large"])
        exit(2)
    }
}

guard let config = try? JSONDecoder().decode(SatfsConfig.self, from: configBuffer),
      let seed = CryptoBox.hexToBytes(config.macIdentitySeedHex), seed.count == 32 else {
    out.send(["type": "error", "message": "Invalid mount configuration JSON"])
    exit(2)
}

// Retain pool and engine strongly for process lifetime
let volumeName = config.deviceDisplayName.isEmpty ? "Android Storage" : config.deviceDisplayName
let mountPoint = config.mountPoint.isEmpty ? "/Volumes/\(volumeName)" : config.mountPoint
let pinnedCertHex = config.expectedCertSha256.lowercased()
let installId = config.deviceInstallId

final class SharedEndpointBox: @unchecked Sendable {
    private let lock = NSLock()
    private var endpoint: NWEndpoint?

    func get() -> NWEndpoint? { lock.lock(); defer { lock.unlock() }; return endpoint }
    func set(_ e: NWEndpoint?) { lock.lock(); endpoint = e; lock.unlock() }
}
let sharedEndpoint = SharedEndpointBox()

let pool = SatClientPool(
    poolSize: config.poolSize,
    preferredChunkSize: config.chunkSizeKB * 1024,
    macInstallId: config.macInstallId,
    macSeed32: seed,
    pinnedPhonePubKeyHex: config.pinnedPhonePubKeyHex.isEmpty ? nil : config.pinnedPhonePubKeyHex,
    targetProvider: {
        // Reuse one Bonjour-resolved endpoint for bulk pool connect so 6 sockets do not race 6 mDNS browsers.
        // On later reconnects (or retry below after failure), always resolve fresh by installId to follow IP changes.
        if let ep = sharedEndpoint.get() {
            return (ep, pinnedCertHex)
        }
        let (endpoint, _, _) = try await BonjourDiscovery.resolveEndpoint(forInstallId: installId, timeout: 12)
        sharedEndpoint.set(endpoint)
        return (endpoint, pinnedCertHex)
    }
)

// Pre-connect pool before mounting so mount never succeeds against an unreachable/unpaired device.
// Attempt 1 uses one freshly resolved Bonjour endpoint for all pool slots; on failure retry once with fresh lookup.
func preconnectOnce() -> Error? {
    let sem = DispatchSemaphore(value: 0)
    let box = ErrorBox()
    Task {
        do {
            try await pool.connectAll()
        } catch {
            box.error = error
        }
        sem.signal()
    }
    _ = sem.wait(timeout: .now() + 35)
    return box.error
}

final class ErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _err: Error?
    var error: Error? {
        get { lock.lock(); defer { lock.unlock() }; return _err }
        set { lock.lock(); _err = newValue; lock.unlock() }
    }
}

sharedEndpoint.set(nil)
var preconnectError = preconnectOnce()
if preconnectError != nil {
    pool.closeAll()
    sharedEndpoint.set(nil)
    preconnectError = preconnectOnce()
}

if let err = preconnectError {
    let msg = (err as? LocalizedError)?.errorDescription ?? err.localizedDescription
    logErr("Pre-connect/authenticate to phone failed: \(msg)")
    out.send(["type": "error", "message": "Could not connect/authenticate to phone before mount: \(msg)"])
    exit(3)
}

let engine = FileSystemEngine(pool: pool, cacheTtlSeconds: config.cacheTtlSeconds)
engine.onMountedCallback = {
    out.send(["type": "mounted", "mountPoint": mountPoint, "volumeName": volumeName])
}

// Coordinates a single graceful unmount between the stdin monitor and the main FUSE loop thread.
// Normal unmount goes exclusively through fuse_exit -> fuse_loop_mt return -> fuse_unmount (macFUSE MFMount),
// which unmounts via Disk Arbitration AND removes the /Volumes/<name> mount-point folder cleanly.
// Raw unmount(2) is only used as a last-resort watchdog if macFUSE's own unmount times out.
final class ShutdownGate {
    private let lock = NSLock()
    private var started = false
    func begin() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if started { return false }
        started = true
        return true
    }
}
let shutdownGate = ShutdownGate()

func fallbackUnmountIfStillMounted(timeoutSeconds: Int) {
    for _ in 0..<(timeoutSeconds * 4) {
        if mountPoint.withCString({ sat_fuse_is_mounted($0) }) == 0 { return }
        Thread.sleep(forTimeInterval: 0.25)
    }
    logErr("watchdog: volume still mounted after \(timeoutSeconds)s — calling unmount(2) fallback")
    _ = mountPoint.withCString { sat_fuse_unmount_path($0, 0) }
    Thread.sleep(forTimeInterval: 1.5)
    if mountPoint.withCString({ sat_fuse_is_mounted($0) }) != 0 {
        _ = mountPoint.withCString { sat_fuse_unmount_path($0, 1) }
        Thread.sleep(forTimeInterval: 1.0)
    }
}

// Stdin monitor: handles explicit unmount commands AND parent process death (stdin EOF -> unmount, no orphans!)
let stdinMonitorThread = Thread {
    while true {
        let line = readLine(strippingNewline: true)
        if line == nil {
            if shutdownGate.begin() {
                logErr("stdin EOF — parent closed or exited; stopping FUSE cleanly so macFUSE unmounts")
                engine.releaseAllOpenHandlesBestEffort()
                sat_fuse_request_stop()
                fallbackUnmountIfStillMounted(timeoutSeconds: 15)
                if mountPoint.withCString({ sat_fuse_is_mounted($0) }) == 0 {
                    _ = mountPoint.withCString { rmdir($0) }
                }
                exit(0)
            }
            return
        }
        guard let line = line, !line.isEmpty,
              let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cmd = obj["cmd"] as? String else { continue }

        if cmd == "unmount" || cmd == "shutdown" {
            if shutdownGate.begin() {
                logErr("received \(cmd) command — stopping FUSE loop for clean macFUSE unmount")
                engine.releaseAllOpenHandlesBestEffort()
                sat_fuse_request_stop()
                // Stay alive (without touching the mount) while main thread runs fuse_unmount via macFUSE.
                // Only watchdog fallback if the process is still alive and mount is still present after 18s.
                Thread.sleep(forTimeInterval: 18.0)
                if mountPoint.withCString({ sat_fuse_is_mounted($0) }) != 0 {
                    fallbackUnmountIfStillMounted(timeoutSeconds: 4)
                }
                if mountPoint.withCString({ sat_fuse_is_mounted($0) }) == 0 {
                    _ = mountPoint.withCString { rmdir($0) }
                }
                out.send(["type": "unmounted", "exitCode": 0])
                exit(0)
            }
            return
        }
    }
}
stdinMonitorThread.name = "SAT-StdinMonitor"
stdinMonitorThread.start()

// Periodic stats emitter (1s interval)
let statsTimer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "app.sat.stats.timer"))
statsTimer.schedule(deadline: .now() + 1.0, repeating: 1.0)
statsTimer.setEventHandler {
    out.send(engine.currentStatsSnapshot())
}
statsTimer.resume()

out.send(["type": "mounting", "mountPoint": mountPoint, "volumeName": volumeName])

var ops = FileSystemEngine.buildOps(ctx: Unmanaged.passUnretained(engine).toOpaque(), engine: engine)
var errBuf = [CChar](repeating: 0, count: 1024)
let rc = mountPoint.withCString { mpC in
    volumeName.withCString { volC in
        sat_fuse_mount_and_run(mpC, volC, &ops, &errBuf, errBuf.count)
    }
}

statsTimer.cancel()
engine.releaseAllOpenHandlesBestEffort()
pool.closeAll()

if rc != 0 {
    let errMsg = errBuf.withUnsafeBufferPointer { buf -> String in
        guard let base = buf.baseAddress, base.pointee != 0 else { return "fuse_mount failed (rc=\(rc))" }
        return String(cString: base)
    }
    logErr("FUSE loop exited with mount/loop error rc=\(rc): \(errMsg)")
    out.send(["type": "error", "message": errMsg])
} else {
    // fuse_unmount(f) inside sat_fuse_mount_and_run already initiated macFUSE's unmount.
    // Give MFMount / Disk Arbitration time to finish unmounting and clean up the mountpoint.
    for _ in 0..<40 {
        if mountPoint.withCString({ sat_fuse_is_mounted($0) }) == 0 { break }
        Thread.sleep(forTimeInterval: 0.25)
    }
    if mountPoint.withCString({ sat_fuse_is_mounted($0) }) != 0 {
        fallbackUnmountIfStillMounted(timeoutSeconds: 4)
    }
}

// Only remove the mount-point directory if it is genuinely empty (rmdir syscall is non-destructive on non-empty dirs).
if mountPoint.withCString({ sat_fuse_is_mounted($0) }) == 0 {
    _ = mountPoint.withCString { rmdir($0) }
}

out.send(["type": "unmounted", "exitCode": Int(rc)])
exit(rc == 0 ? 0 : Int32(min(120, max(1, -rc))))
