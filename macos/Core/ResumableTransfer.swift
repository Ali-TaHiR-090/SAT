import Foundation
import Combine
import Network
import CryptoKit
import Darwin

public enum TransferDirection: String, Codable {
    case upload = "Upload"
    case download = "Download"
}

public enum TransferStatus: Equatable {
    case queued
    case preparing(String)
    case active
    case completed
    case skipped(String)
    case failed(String)
    case canceled

    public var isTerminal: Bool {
        switch self {
        case .completed, .skipped, .failed, .canceled: return true
        default: return false
        }
    }

    public var label: String {
        switch self {
        case .queued: return "Queued"
        case .preparing(let s): return s
        case .active: return "Transferring"
        case .completed: return "Completed"
        case .skipped(let s): return "Skipped (\(s))"
        case .failed(let m): return "Failed: \(m)"
        case .canceled: return "Cancelled"
        }
    }
}

public struct TransferItem: Identifiable, Equatable {
    public let id: UUID
    public var direction: TransferDirection
    public var localURL: URL
    public var remotePath: String
    public var fileSize: UInt64
    public var bytesDone: UInt64
    public var bytesPerSecond: Double
    public var status: TransferStatus
    public var conflictPolicy: ConflictPolicy
    public var verifyHash: Bool
    public var createdAt: Date
    public var updatedAt: Date

    public var progressFraction: Double {
        guard fileSize > 0 else { return status == .completed ? 1.0 : 0.0 }
        return min(1.0, Double(bytesDone) / Double(fileSize))
    }

    public var progressPercent: Int { Int(progressFraction * 100) }

    public var etaString: String {
        guard status == .active, bytesPerSecond > 1024 else { return "—" }
        let remaining = Double(fileSize > bytesDone ? fileSize - bytesDone : 0) / bytesPerSecond
        if remaining.isInfinite || remaining.isNaN || remaining > 86_400 { return "—" }
        if remaining < 60 { return String(format: "%ds", Int(remaining)) }
        let mins = Int(remaining) / 60
        let secs = Int(remaining) % 60
        return String(format: "%dm %02ds", mins, secs)
    }

    public var speedString: String {
        guard status == .active else { return "—" }
        let mb = bytesPerSecond / (1024.0 * 1024.0)
        return String(format: "%.2f MB/s", mb)
    }

    public var sourceDescription: String {
        direction == .upload ? localURL.path : remotePath
    }

    public var destinationDescription: String {
        direction == .upload ? remotePath : localURL.path
    }
}

public final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    public init() {}

    public func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
    }

    public var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }
}

/// Manages queued and concurrent verified transfers between this Mac and Android devices.
@MainActor
public final class TransferQueueManager: ObservableObject {
    @Published public private(set) var items: [TransferItem] = []
    @Published public var defaultConflictPolicy: ConflictPolicy = .replace

    private struct JobContext {
        let id: UUID
        let installId: String
        let task: Task<Void, Never>
        let cancelFlag: CancelFlag
        var token: String?
        var transferConnection: SatConnection?
    }

    private var jobs: [UUID: JobContext] = [:]
    private var connectionFactory: (String) async throws -> SatConnection

    public init(connectionFactory: @escaping (String) async throws -> SatConnection) {
        self.connectionFactory = connectionFactory
    }

    public func setConnectionFactory(_ factory: @escaping (String) async throws -> SatConnection) {
        self.connectionFactory = factory
    }

    private static func joinRemote(_ dir: String, _ name: String) -> String {
        let clean = dir.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return clean.isEmpty ? "/" + name : "/" + clean + "/" + name
    }

    public func enqueueUploads(localURLs: [URL], deviceInstallId: String, remoteDirectory: String, policy: ConflictPolicy? = nil, customIds: [UUID]? = nil) {
        let chosenPolicy = policy ?? defaultConflictPolicy
        for (idx, url) in localURLs.enumerated() {
            let remotePath = Self.joinRemote(remoteDirectory, url.lastPathComponent)
            var size: UInt64 = 0
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let s = attrs[.size] as? NSNumber {
                size = s.uint64Value
            }
            let item = TransferItem(
                id: (customIds != nil && idx < customIds!.count) ? customIds![idx] : UUID(), direction: .upload, localURL: url, remotePath: remotePath,
                fileSize: size, bytesDone: 0, bytesPerSecond: 0, status: .queued,
                conflictPolicy: chosenPolicy, verifyHash: AppPreferences.verifySha256InManager,
                createdAt: Date(), updatedAt: Date()
            )
            items.append(item)
            startJobIfCapacity(deviceInstallId: deviceInstallId, id: item.id)
        }
    }

    public func enqueueDownloads(remotePaths: [String], deviceInstallId: String, localDirectory: URL, policy: ConflictPolicy? = nil) {
        let chosenPolicy = policy ?? defaultConflictPolicy
        for remote in remotePaths {
            let name = (remote as NSString).lastPathComponent
            let localURL = localDirectory.appendingPathComponent(name)
            let item = TransferItem(
                id: UUID(), direction: .download, localURL: localURL, remotePath: remote,
                fileSize: 0, bytesDone: 0, bytesPerSecond: 0, status: .queued,
                conflictPolicy: chosenPolicy, verifyHash: AppPreferences.verifySha256InManager,
                createdAt: Date(), updatedAt: Date()
            )
            items.append(item)
            startJobIfCapacity(deviceInstallId: deviceInstallId, id: item.id)
        }
    }

    public func cancel(id: UUID) {
        cancelJob(id, userInitiated: true)
    }

    public func retry(id: UUID, deviceInstallId: String) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        if jobs[id] != nil { cancelJob(id, userInitiated: true) }
        guard let freshIdx = items.firstIndex(where: { $0.id == id }) else { return }
        items[freshIdx].status = .queued
        items[freshIdx].bytesPerSecond = 0
        items[freshIdx].updatedAt = Date()
        startJobIfCapacity(deviceInstallId: deviceInstallId, id: id)
        _ = idx
    }

    public func clearFinished() {
        let activeIds = Set(jobs.keys)
        items.removeAll { $0.status.isTerminal && !activeIds.contains($0.id) }
    }

    public func clearCompleted() {
        items.removeAll { $0.status == .completed }
    }

    // MARK: - Queue scheduling

    private func activeJobCount() -> Int {
        jobs.values.filter { !$0.task.isCancelled }.count
    }

    private func startJobIfCapacity(deviceInstallId: String, id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }), items[idx].status == .queued else { return }
        if activeJobCount() >= AppPreferences.maxConcurrentTransfers { return }

        let flag = CancelFlag()
        let capturedId = id
        let capturedInstall = deviceInstallId
        let task = Task { [weak self] in
            guard let self = self else { return }
            await self.executeJob(id: capturedId, deviceInstallId: capturedInstall, flag: flag)
        }
        jobs[id] = JobContext(id: id, installId: deviceInstallId, task: task, cancelFlag: flag, token: nil, transferConnection: nil)
    }

    private func cancelJob(_ id: UUID, userInitiated: Bool) {
        guard let job = jobs.removeValue(forKey: id) else {
            if let idx = items.firstIndex(where: { $0.id == id }), !items[idx].status.isTerminal {
                items[idx].status = .canceled
            }
            return
        }
        job.cancelFlag.cancel()
        job.task.cancel()
        job.transferConnection?.close()

        if userInitiated {
            let token = job.token
            let installId = job.installId
            let factory = connectionFactory
            if let token = token {
                Task.detached(priority: .utility) {
                    if let conn = try? await factory(installId) {
                        _ = try? await SingleSocketClient(conn: conn).xferAbort(token: token)
                        conn.close()
                    }
                }
            }
            if let idx = items.firstIndex(where: { $0.id == id }) {
                items[idx].status = .canceled
                items[idx].bytesPerSecond = 0
            }
        }
    }

    // MARK: - Job execution with bounded retries on network interruption

    private func executeJob(id: UUID, deviceInstallId: String, flag: CancelFlag) async {
        defer {
            jobs.removeValue(forKey: id)
            if let next = items.first(where: { $0.status == .queued && jobs[$0.id] == nil }) {
                startJobIfCapacity(deviceInstallId: deviceInstallId, id: next.id)
            }
        }

        let maxAutoRetries = 3
        var attempt = 0
        while true {
            if flag.isCancelled || Task.isCancelled { return }
            do {
                guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
                let snapshot = items[idx]
                updateItem(id) { $0.status = .active }
                switch snapshot.direction {
                case .upload:
                    try await runUpload(id: id, item: snapshot, deviceInstallId: deviceInstallId, flag: flag)
                case .download:
                    try await runDownload(id: id, item: snapshot, deviceInstallId: deviceInstallId, flag: flag)
                }
                return
            } catch is CancellationError {
                return
            } catch let err as SatError where err.code == StatusCode.canceled {
                return
            } catch {
                if flag.isCancelled { return }
                let se = SatError.from(error)
                let isTransient = (se.code == StatusCode.disconnected || se.code == StatusCode.timedout ||
                                   se.code == StatusCode.io && (se.messageText.contains("closed") || se.messageText.contains("EOF")))
                attempt += 1
                if isTransient && attempt <= maxAutoRetries {
                    updateItem(id) {
                        $0.status = .preparing("Reconnecting (retry \(attempt)/\(maxAutoRetries))…")
                        $0.bytesPerSecond = 0
                    }
                    try? await Task.sleep(nanoseconds: UInt64(Double(attempt) * 2.0 * 1_000_000_000))
                    if flag.isCancelled { return }
                    continue
                } else {
                    updateItem(id) {
                        $0.status = .failed(se.errorDescription ?? "Transfer failed")
                        $0.bytesPerSecond = 0
                    }
                    return
                }
            }
        }
    }

    // MARK: - Verified Upload (Mac -> Phone via XFER_* atomic commit)

    private func runUpload(id: UUID, item: TransferItem, deviceInstallId: String, flag: CancelFlag) async throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: item.localURL.path) else {
            throw SatError(code: StatusCode.noent, message: "Local source file no longer exists: \(item.localURL.lastPathComponent)")
        }
        let attrs = try fm.attributesOfItem(atPath: item.localURL.path)
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? item.fileSize
        updateItem(id) { $0.fileSize = size }

        var expectedSha: Data? = nil
        if item.verifyHash {
            let fileURL = item.localURL
            updateItem(id) { $0.status = .preparing("Hashing local file…") }
            let digest = try await Task.detached(priority: .userInitiated) { () throws -> Data in
                let fh = try FileHandle(forReadingFrom: fileURL)
                defer { try? fh.close() }
                var hasher = SHA256()
                var total: UInt64 = 0
                while true {
                    if flag.isCancelled { throw CancellationError() }
                    let data: Data? = try await Self.runBlockingIO { try fh.read(upToCount: 2 * 1024 * 1024) }
                    guard let data = data, !data.isEmpty else { break }
                    hasher.update(data: data)
                    total += UInt64(data.count)
                }
                return Data(hasher.finalize())
            }.value
            if flag.isCancelled { throw CancellationError() }
            expectedSha = digest
            updateItem(id) { $0.bytesDone = 0; $0.status = .active }
        }

        let conn = try await connectionFactory(deviceInstallId)
        jobs[id]?.transferConnection = conn
        defer { conn.close() }
        let single = SingleSocketClient(conn: conn)

        let start = try await single.xferStart(destPath: item.remotePath, totalSize: size, sha256: expectedSha, policy: item.conflictPolicy)
        if start.skipped {
            updateItem(id) { $0.status = .skipped("already exists") }
            return
        }
        let token = start.token
        jobs[id]?.token = token

        var offset = min(start.resumeOffset, size)
        updateItem(id) { $0.bytesDone = offset }

        let fileURL = item.localURL
        let fh = try FileHandle(forReadingFrom: fileURL)
        defer { try? fh.close() }
        _ = try await Self.runBlockingIO { () throws -> Bool in try fh.seek(toOffset: offset); return true }

        let chunkSize = min(2 * 1024 * 1024, 4 * 1024 * 1024)
        var window: [(Date, UInt64)] = []

        do {
            while offset < size {
                if flag.isCancelled || Task.isCancelled { throw CancellationError() }
                let toRead = min(chunkSize, Int(size - offset))
                let data = try await Self.runBlockingIO { try fh.read(upToCount: toRead) } ?? Data()
                guard !data.isEmpty else {
                    throw SatError(code: StatusCode.io, message: "Unexpected end of local file while reading")
                }
                let newOffset = try await single.xferWrite(token: token, offset: offset, data: data)
                // XFER_WRITE returns cumulative server offset (offset + bytesWritten) per protocol spec
                guard newOffset == offset + UInt64(data.count) else {
                    throw SatError(code: StatusCode.io, message: "Server reported unexpected write offset \(newOffset), expected \(offset + UInt64(data.count))")
                }
                offset = newOffset
                let now = Date()
                window.append((now, UInt64(data.count)))
                window.removeAll { now.timeIntervalSince($0.0) > 3.0 }
                let bytesInWindow = window.reduce(UInt64(0)) { $0 + $1.1 }
                updateItem(id) { $0.bytesDone = min(offset, size); $0.bytesPerSecond = Double(bytesInWindow) / 3.0 }
            }
        } catch {
            if flag.isCancelled {
                _ = try? await single.xferAbort(token: token)
            }
            throw error
        }

        _ = try await single.xferCommit(token: token)
        updateItem(id) { $0.bytesDone = size; $0.status = .completed; $0.bytesPerSecond = 0 }
        jobs[id]?.token = nil
    }

    // MARK: - Verified Download (Phone -> Mac with .satpart + SHA-256 atomic replacement)

    private func runDownload(id: UUID, item: TransferItem, deviceInstallId: String, flag: CancelFlag) async throws {
        let fm = FileManager.default
        let conn = try await connectionFactory(deviceInstallId)
        jobs[id]?.transferConnection = conn
        defer { conn.close() }
        let single = SingleSocketClient(conn: conn)

        let info = try await single.stat(item.remotePath)
        if info.isDir {
            throw SatError(code: StatusCode.isdir, message: "Folder downloads are not supported in single-file queue (copy folder via Finder volume instead)")
        }
        let size = info.size
        updateItem(id) { $0.fileSize = size }

        var finalLocalURL = item.localURL
        if fm.fileExists(atPath: finalLocalURL.path) {
            switch item.conflictPolicy {
            case .skip:
                updateItem(id) { $0.status = .skipped("local file exists") }
                return
            case .keepBoth:
                finalLocalURL = uniqueLocalURL(for: finalLocalURL)
                updateItem(id) { $0.localURL = finalLocalURL }
            case .replace, .fail:
                if item.conflictPolicy == .fail {
                    throw SatError(code: StatusCode.exist, message: "Local destination already exists")
                }
            }
        }

        let partURL = finalLocalURL.deletingLastPathComponent().appendingPathComponent(".\(finalLocalURL.lastPathComponent).satpart")
        let metaURL = finalLocalURL.deletingLastPathComponent().appendingPathComponent(".\(finalLocalURL.lastPathComponent).satpart.json")

        var resumeOffset: UInt64 = 0
        if fm.fileExists(atPath: partURL.path),
           let metaData = try? Data(contentsOf: metaURL),
           let metaObj = try? JSONSerialization.jsonObject(with: metaData) as? [String: Any],
           (metaObj["remotePath"] as? String) == item.remotePath,
           ((metaObj["size"] as? NSNumber)?.uint64Value ?? 0) == size {
            let existingSize = ((try? fm.attributesOfItem(atPath: partURL.path))?[.size] as? NSNumber)?.uint64Value ?? 0
            resumeOffset = min(existingSize, size)
        } else {
            try? fm.removeItem(at: partURL)
            try? fm.removeItem(at: metaURL)
            fm.createFile(atPath: partURL.path, contents: nil)
            if let meta = try? JSONSerialization.data(withJSONObject: ["remotePath": item.remotePath, "size": NSNumber(value: size)]) {
                try? meta.write(to: metaURL)
            }
        }

        let (handleId, _, _) = try await single.openRead(path: item.remotePath)
        var handleOpen = true
        defer {
            if handleOpen {
                Task.detached { _ = try? await single.release(handleId: handleId, commit: false) }
            }
        }

        let fh = try FileHandle(forWritingTo: partURL)
        try await Self.runBlockingIO { () throws -> Bool in
            try fh.truncate(atOffset: resumeOffset)
            try fh.seek(toOffset: resumeOffset)
            return true
        }

        var offset = resumeOffset
        updateItem(id) { $0.bytesDone = offset }
        let chunkSize = min(2 * 1024 * 1024, 4 * 1024 * 1024)
        var window: [(Date, UInt64)] = []

        do {
            while offset < size {
                if flag.isCancelled || Task.isCancelled { throw CancellationError() }
                let toRead = min(chunkSize, Int(size - offset))
                let data = try await single.readData(handleId: handleId, offset: offset, count: toRead)
                if data.isEmpty {
                    throw SatError(code: StatusCode.disconnected, message: "Server returned EOF before expected byte count (connection interrupted?)")
                }
                let writtenData = data
                _ = try await Self.runBlockingIO { try fh.write(contentsOf: writtenData); return true }
                offset += UInt64(data.count)
                let now = Date()
                window.append((now, UInt64(data.count)))
                window.removeAll { now.timeIntervalSince($0.0) > 3.0 }
                let bytesInWindow = window.reduce(UInt64(0)) { $0 + $1.1 }
                updateItem(id) { $0.bytesDone = offset; $0.bytesPerSecond = Double(bytesInWindow) / 3.0 }
            }

            _ = try await Self.runBlockingIO { try fh.synchronize(); try fh.close(); return true }
            _ = try? await single.release(handleId: handleId, commit: false)
            handleOpen = false

            if item.verifyHash {
                updateItem(id) { $0.status = .preparing("Verifying SHA-256…") }
                let partCopy = partURL
                let localSha = try await Task.detached(priority: .userInitiated) { () throws -> Data in
                    let f = try FileHandle(forReadingFrom: partCopy)
                    defer { try? f.close() }
                    var hasher = SHA256()
                    while true {
                        if flag.isCancelled { throw CancellationError() }
                        let d = try f.read(upToCount: 2 * 1024 * 1024) ?? Data()
                        if d.isEmpty { break }
                        hasher.update(data: d)
                    }
                    return Data(hasher.finalize())
                }.value
                let remoteSha = try await single.hash(item.remotePath)
                if localSha != remoteSha.1 {
                    // Corrupt transfer — delete partial so retry restarts cleanly; never touch local destination
                    try? fm.removeItem(at: partURL)
                    try? fm.removeItem(at: metaURL)
                    throw SatError(code: StatusCode.io, message: "SHA-256 mismatch after download — local destination left unchanged")
                }
            }
        } catch {
            try? fh.close()
            if flag.isCancelled {
                try? fm.removeItem(at: partURL)
                try? fm.removeItem(at: metaURL)
            }
            throw error
        }

        // Atomic placement into final destination (original destination untouched until verified)
        if fm.fileExists(atPath: finalLocalURL.path) {
            _ = try fm.replaceItemAt(finalLocalURL, withItemAt: partURL)
        } else {
            try fm.moveItem(at: partURL, to: finalLocalURL)
        }
        try? fm.removeItem(at: metaURL)
        updateItem(id) { $0.bytesDone = size; $0.status = .completed; $0.bytesPerSecond = 0 }
    }

    private nonisolated static func runBlockingIO<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do { cont.resume(returning: try work()) }
                catch { cont.resume(throwing: error) }
            }
        }
    }

    private func uniqueLocalURL(for url: URL) -> URL {
        let dir = url.deletingLastPathComponent()
        let name = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        var candidate = url
        for i in 1..<10_000 {
            let newName = ext.isEmpty ? "\(name) (\(i))" : "\(name) (\(i)).\(ext)"
            candidate = dir.appendingPathComponent(newName)
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
        }
        return candidate
    }

    private func updateItem(_ id: UUID, _ mutate: (inout TransferItem) -> Void) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        mutate(&items[idx])
        items[idx].updatedAt = Date()
    }
}

/// Direct RPC helper over a single dedicated SatConnection (used by resumable transfers).
public final class SingleSocketClient: @unchecked Sendable {
    private let conn: SatConnection
    public init(conn: SatConnection) { self.conn = conn }

    public func stat(_ path: String) async throws -> EntryInfo {
        let w = ByteWriter(); w.string(path)
        let d = try await conn.sendFrame(opcode: Op.stat, payload: w.toData(), timeout: 20)
        return try EntryInfo(reader: ByteReader(d).statusOrThrow())
    }

    public func openRead(path: String) async throws -> (UInt64, EntryInfo, String) {
        let w = ByteWriter()
        w.string(path); w.u32(0); w.u32(ConflictPolicy.fail.rawValue)
        let d = try await conn.sendFrame(opcode: Op.openFile, payload: w.toData(), timeout: 60)
        let r = try ByteReader(d).statusOrThrow()
        let h = try r.u64()
        return try (h, EntryInfo(reader: r), r.string())
    }

    public func readData(handleId: UInt64, offset: UInt64, count: Int) async throws -> Data {
        let w = ByteWriter()
        w.u64(handleId); w.u64(offset); w.u32(UInt32(min(count, 4 * 1024 * 1024)))
        let d = try await conn.sendFrame(opcode: Op.read, payload: w.toData(), timeout: 120)
        let r = try ByteReader(d).statusOrThrow()
        let n = Int(try r.u32())
        return try r.raw(n)
    }

    public func release(handleId: UInt64, commit: Bool) async throws -> EntryInfo? {
        let w = ByteWriter(); w.u64(handleId); w.bool(commit)
        let d = try await conn.sendFrame(opcode: Op.release, payload: w.toData(), timeout: 30)
        let r = try ByteReader(d).statusOrThrow()
        return try EntryInfo(reader: r)
    }

    public func hash(_ path: String) async throws -> (UInt64, Data) {
        let w = ByteWriter(); w.string(path)
        let d = try await conn.sendFrame(opcode: Op.hash, payload: w.toData(), timeout: 600)
        let r = try ByteReader(d).statusOrThrow()
        return try (r.u64(), r.bytes(maxLen: 64))
    }

    public func xferStart(destPath: String, totalSize: UInt64, sha256: Data?, policy: ConflictPolicy) async throws -> (resumeOffset: UInt64, token: String, actualDestPath: String, skipped: Bool) {
        let w = ByteWriter()
        w.string(destPath); w.u64(totalSize)
        if let s = sha256, s.count == 32 { w.bytes(s) } else { w.bytes(Data()) }
        w.u32(policy.rawValue)
        let d = try await conn.sendFrame(opcode: Op.xferStart, payload: w.toData(), timeout: 30)
        let r = try ByteReader(d).statusOrThrow()
        return try (r.u64(), r.string(), r.string(), r.bool())
    }

    public func xferWrite(token: String, offset: UInt64, data: Data) async throws -> UInt64 {
        let w = ByteWriter()
        w.string(token); w.u64(offset); w.u32(UInt32(data.count)); w.raw(data)
        let d = try await conn.sendFrame(opcode: Op.xferWrite, payload: w.toData(), timeout: 120)
        let r = try ByteReader(d).statusOrThrow()
        return try r.u64()
    }

    public func xferCommit(token: String) async throws -> (EntryInfo, String) {
        let w = ByteWriter(); w.string(token)
        let d = try await conn.sendFrame(opcode: Op.xferCommit, payload: w.toData(), timeout: 600)
        let r = try ByteReader(d).statusOrThrow()
        return try (EntryInfo(reader: r), r.string())
    }

    public func xferAbort(token: String) async throws {
        let w = ByteWriter(); w.string(token)
        let d = try await conn.sendFrame(opcode: Op.xferAbort, payload: w.toData(), timeout: 20)
        _ = try ByteReader(d).statusOrThrow()
    }
}
