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

        // Route stderr to per-device log file in ~/Library/Logs/SAT
        let logsDir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Logs/SAT", isDirectory: true)
        try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let logFile = logsDir.appendingPathComponent("satfs-\(deviceInstallId.prefix(8)).log")
        if !FileManager.default.fileExists(atPath: logFile.path) {
            FileManager.default.createFile(atPath: logFile.path, contents: nil)
        }
        if let fh = try? FileHandle(forWritingTo: logFile) {
            try? fh.seekToEnd()
            proc.standardError = fh
        }

        let pidBox = SessionBox()
        proc.terminationHandler = { [weak self] p in
            guard let self = self else { return }
            self.closeStdin()
            // Orphan prevention: if helper died unexpectedly while volume still mounted, unmount cleanly
            if MountSession.isPathMounted(self.mountPoint) {
                MountSession.unmountPath(self.mountPoint)
            }
            self.onTermination?(p.terminationStatus)
        }

        try proc.run()
        process = proc
        pidBox.pid = proc.processIdentifier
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
        // After 6s if still running, escalate cleanly
        DispatchQueue.global().asyncAfter(deadline: .now() + 6.0) { [weak self] in
            guard let self = self else { return }
            if let p = self.process, p.isRunning {
                p.terminate()
            }
            if MountSession.isPathMounted(self.mountPoint) {
                MountSession.unmountPath(self.mountPoint)
            }
        }
    }

    static func isPathMounted(_ path: String) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/sbin/mount")
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        do {
            try proc.run()
        } catch {
            return false
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        let text = String(data: data, encoding: .utf8) ?? ""
        for line in text.split(separator: "\n") {
            // Format: "<device> on <mountpoint> (<opts>)"
            if let range = line.range(of: " on "), let openIdx = line.range(of: " (") {
                let mp = String(line[range.upperBound..<openIdx.lowerBound])
                if mp == path { return true }
            }
        }
        return false
    }

    @discardableResult
    static func unmountPath(_ path: String, force: Bool = false) -> Bool {
        // Direct syscall first (cleanest, no subprocess)
        let rc = Darwin.unmount(path, force ? MNT_FORCE : 0)
        if rc == 0 { return true }
        // Fallback to /sbin/umount
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/sbin/umount")
        proc.arguments = force ? ["-f", path] : [path]
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0 || !isPathMounted(path)
        } catch {
            return !isPathMounted(path)
        }
    }

    static func findAvailableMountPoint(volumeName: String) -> String {
        let safeName = volumeName.isEmpty ? "Android" : volumeName.replacingOccurrences(of: "/", with: "-")
        var candidate = "/Volumes/\(safeName)"
        var suffix = 2
        while isPathMounted(candidate) || FileManager.default.fileExists(atPath: candidate) {
            candidate = "/Volumes/\(safeName) \(suffix)"
            suffix += 1
            if suffix > 50 { break }
        }
        return candidate
    }
}

private final class SessionBox {
    var pid: Int32 = 0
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
