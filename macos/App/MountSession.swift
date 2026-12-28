import Foundation
import Darwin
import SATCore

/// Supervises one `satfs` helper process for a mounted Android volume.
final class MountSession {
    let deviceInstallId: String
    let deviceDisplayName: String
    let mountPoint: String

    private(set) var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutBuffer = Data()
    private let eventLock = NSLock()
    private(set) var isUnmountRequested = false

    var onEvent: (([String: Any]) -> Void)?
    var onTermination: ((Int32) -> Void)?

    init(deviceInstallId: String, deviceDisplayName: String, mountPoint: String) {
        self.deviceInstallId = deviceInstallId
        self.deviceDisplayName = deviceDisplayName
        self.mountPoint = mountPoint
    }

    private static func locateSatfsBinary() -> String? {
        let fm = FileManager.default
        // 1. Inside app bundle Contents/Helpers/satfs
        let bundleHelper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/satfs").path
        if fm.isExecutableFile(atPath: bundleHelper) { return bundleHelper }

        // 2. Next to .app in build products directory (DerivedData debug convenience)
        let sibling = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("satfs").path
        if fm.isExecutableFile(atPath: sibling) { return sibling }

        return nil
    }

    static func helperExists() -> Bool {
        return locateSatfsBinary() != nil
    }

    func start(config: SatfsConfigPayload) throws {
        guard let binaryPath = Self.locateSatfsBinary() else {
            throw SatError(code: StatusCode.io, message: "satfs helper binary was not found inside SAT.app")
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binaryPath)
        proc.arguments = ["--mount"]

        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe

        // Route stderr to per-device log file in ~/Library/Logs/SAT (append for history; timestamps added by reader if needed)
        let logsDir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Logs/SAT", isDirectory: true)
        try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let logFile = logsDir.appendingPathComponent("satfs-\(deviceInstallId.prefix(8)).log")
        if !FileManager.default.fileExists(atPath: logFile.path) {
            FileManager.default.createFile(atPath: logFile.path, contents: nil)
        }
        if let fh = try? FileHandle(forWritingTo: logFile) {
            try? fh.seekToEnd()
            let banner = "\n--- SAT starting satfs at \(ISO8601DateFormatter().string(from: Date())) ---\n"
            try? fh.write(contentsOf: Data(banner.utf8))
            proc.standardError = fh
        }

        proc.terminationHandler = { [weak self] p in
            guard let self = self else { return }
            self.closeStdin()
            // Orphan prevention ONLY if helper died/crashed while volume still mounted.
            if MountSession.isPathMounted(self.mountPoint) {
                MountSession.unmountPath(self.mountPoint)
            }
            MountSession.removeEmptyMountPoint(self.mountPoint)
            self.onTermination?(p.terminationStatus)
        }

        try proc.run()
        process = proc
        stdinHandle = inPipe.fileHandleForWriting

        // Send initial config JSON line
        let data = try JSONEncoder().encode(config)
        var line = data
        line.append(0x0A)
        try inPipe.fileHandleForWriting.write(contentsOf: line)

        // Stream stdout lines asynchronously
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self = self else { return }
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self.eventLock.lock()
            self.stdoutBuffer.append(chunk)
            while let nl = self.stdoutBuffer.firstIndex(of: 0x0A) {
                let lineData = self.stdoutBuffer.subdata(in: 0..<nl)
                self.stdoutBuffer.removeSubrange(0...nl)
                self.eventLock.unlock()
                if let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] {
                    self.onEvent?(obj)
                }
                self.eventLock.lock()
            }
            self.eventLock.unlock()
        }
    }

    private func closeStdin() {
        if let h = stdinHandle {
            try? h.close()
            stdinHandle = nil
        }
    }

    func requestUnmount() {
        isUnmountRequested = true
        if let h = stdinHandle, let data = "{\"cmd\":\"unmount\"}\n".data(using: .utf8) {
            do {
                try h.write(contentsOf: data)
            } catch {
                closeStdin()
            }
        }
        // Give satfs + macFUSE MFMount generous time (16s) to unmount cleanly via fuse_unmount before escalating.
        // Never touch the mount with raw unmount(2) while macFUSE's own teardown is progressing.
        DispatchQueue.global().asyncAfter(deadline: .now() + 16.0) { [weak self] in
            guard let self = self else { return }
            if MountSession.isPathMounted(self.mountPoint) {
                MountSession.unmountPath(self.mountPoint)
                Thread.sleep(forTimeInterval: 1.5)
            }
            if let p = self.process, p.isRunning {
                p.terminate()
            }
            MountSession.removeEmptyMountPoint(self.mountPoint)
        }
    }

    /// Fast statfs-based check: returns true only if `path` is currently a live macfuse mount.
    static func isPathMounted(_ path: String) -> Bool {
        var st = Darwin.statfs()
        guard statfs(path, &st) == 0 else { return false }
        let fstype = withUnsafeBytes(of: &st.f_fstypename) { raw -> String in
            guard let base = raw.bindMemory(to: CChar.self).baseAddress else { return "" }
            return String(cString: base)
        }
        return fstype == "macfuse" || fstype.hasPrefix("macfuse")
    }

    /// Removes a mount-point directory ONLY if it is genuinely empty (rmdir syscall cannot delete files).
    static func removeEmptyMountPoint(_ path: String) {
        guard path.hasPrefix("/Volumes/"), !isPathMounted(path) else { return }
        _ = rmdir(path)
    }

    @discardableResult
    static func unmountPath(_ path: String, force: Bool = false) -> Bool {
        guard isPathMounted(path) else {
            removeEmptyMountPoint(path)
            return true
        }
        // Last-resort path when helper failed to unmount on its own.
        let rc = Darwin.unmount(path, force ? MNT_FORCE : 0)
        if rc == 0 || !isPathMounted(path) {
            removeEmptyMountPoint(path)
            return true
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/sbin/umount")
        proc.arguments = force ? ["-f", path] : [path]
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {}
        if !isPathMounted(path) { removeEmptyMountPoint(path) }
        return !isPathMounted(path)
    }

    static func findAvailableMountPoint(volumeName: String) -> String {
        let safeName = volumeName.isEmpty ? "Android" : volumeName.replacingOccurrences(of: "/", with: "-")
        let fm = FileManager.default
        func reusable(_ candidate: String) -> Bool {
            if isPathMounted(candidate) { return false }
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: candidate, isDirectory: &isDir) {
                // Stale empty leftover mount-point folder: reuse it directly.
                // macFUSE's privileged mount service mounts over existing empty dirs and removes them
                // on clean unmount (non-root rmdir cannot remove entries in root-owned /Volumes itself).
                guard isDir.boolValue, let items = try? fm.contentsOfDirectory(atPath: candidate), items.isEmpty else {
                    return false
                }
                _ = rmdir(candidate)
                return !isPathMounted(candidate)
            }
            return true
        }

        let base = "/Volumes/\(safeName)"
        if reusable(base) { return base }
        for suffix in 2...50 {
            let candidate = "\(base) \(suffix)"
            if reusable(candidate) { return candidate }
        }
        return "\(base) \(Int(Date().timeIntervalSince1970) % 1000)"
    }
}

struct SatfsConfigPayload: Encodable {
    let deviceInstallId: String
    let deviceDisplayName: String
    let mountPoint: String
    let expectedCertSha256: String
    let pinnedPhonePubKeyHex: String
    let macInstallId: String
    let macIdentitySeedHex: String
    let chunkSizeKB: Int
    let poolSize: Int
    let cacheTtlSeconds: Double
}
