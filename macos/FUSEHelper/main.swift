import Foundation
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

let pool = SatClientPool(
    poolSize: config.poolSize,
    preferredChunkSize: config.chunkSizeKB * 1024,
    macInstallId: config.macInstallId,
    macSeed32: seed,
    pinnedPhonePubKeyHex: config.pinnedPhonePubKeyHex.isEmpty ? nil : config.pinnedPhonePubKeyHex,
    targetProvider: {
        // Always resolve via Bonjour by persistent device UUID (follows IP changes automatically),
        // and always pin TLS to the cert hash recorded at pairing time.
        let (endpoint, _, _) = try await BonjourDiscovery.resolveEndpoint(forInstallId: installId, timeout: 10)
        return (endpoint, pinnedCertHex)
    }
)

// Pre-connect pool before mounting so mount never succeeds against an unreachable/unpaired device
let preconnectSem = DispatchSemaphore(value: 0)
var preconnectError: Error?
Task {
    do {
        try await pool.connectAll()
    } catch {
        preconnectError = error
    }
    preconnectSem.signal()
}
_ = preconnectSem.wait(timeout: .now() + 30)

if let err = preconnectError {
    let msg = (err as? LocalizedError)?.errorDescription ?? err.localizedDescription
    out.send(["type": "error", "message": "Could not connect/authenticate to phone before mount: \(msg)"])
    exit(3)
}

let engine = FileSystemEngine(pool: pool, cacheTtlSeconds: config.cacheTtlSeconds)
engine.onMountedCallback = {
    out.send(["type": "mounted", "mountPoint": mountPoint, "volumeName": volumeName])
}

// Stdin monitor: handles explicit unmount commands AND parent process death (stdin EOF -> unmount, no orphans!)
let stdinMonitorThread = Thread {
    while true {
        let line = readLine(strippingNewline: true)
        if line == nil {
            // Parent died or closed stdin pipe — cleanly stop and unmount immediately so volume never orphans.
            logErr("stdin EOF — parent closed or exited; unmounting volume to prevent orphaned mount")
            sat_fuse_request_stop()
            _ = sat_fuse_unmount_path(mountPoint, 0)
            Thread.sleep(forTimeInterval: 0.8)
            _ = sat_fuse_unmount_path(mountPoint, 1)
            exit(0)
        }
        guard let line = line, !line.isEmpty,
              let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cmd = obj["cmd"] as? String else { continue }

        if cmd == "unmount" || cmd == "shutdown" {
            logErr("received \(cmd) command — stopping FUSE loop")
            engine.releaseAllOpenHandlesBestEffort()
            sat_fuse_request_stop()
            // Watchdog fallback in case loop is stuck on an I/O syscall
            Thread.sleep(forTimeInterval: 4.0)
            _ = sat_fuse_unmount_path(mountPoint, 0)
            Thread.sleep(forTimeInterval: 1.0)
            _ = sat_fuse_unmount_path(mountPoint, 1)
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
Thread.sleep(forTimeInterval: 0.2)
_ = sat_fuse_unmount_path(mountPoint, 0)
out.send(["type": "unmounted", "exitCode": Int(rc)])
exit(rc == 0 ? 0 : Int32(min(120, max(1, -rc))))
