import Foundation
import Network
import Darwin

public struct StatFsInfo {
    public let totalBytes: UInt64
    public let availBytes: UInt64
    public let blockSize: UInt32
}

public struct DeviceHelloInfo {
    public let maxChunkSize: Int
    public let deviceName: String
    public let modelId: String
    public let androidRelease: String
    public let apiLevel: Int
}

/// Pool of persistent, mutually-authenticated TLS connections for concurrent, pipelined RPC.
public final class SatClientPool: @unchecked Sendable {
    private let lock = NSLock()
    private var connections: [SatConnection?] = []
    private var deadFlags: [Bool] = []
    private var rrIndex = 0
    private let poolSize: Int
    private let targetProvider: () async throws -> (NWEndpoint, String)
    private let macInstallId: String
    private let macSeed32: Data
    private let pinnedPhonePubKeyHex: String?

    public private(set) var negotiatedChunkSize: Int
    public private(set) var helloInfo: DeviceHelloInfo?

    public init(
        poolSize: Int,
        preferredChunkSize: Int,
        macInstallId: String,
        macSeed32: Data,
        pinnedPhonePubKeyHex: String?,
        targetProvider: @escaping () async throws -> (NWEndpoint, String)
    ) {
        self.poolSize = max(1, min(16, poolSize))
        self.negotiatedChunkSize = min(max(64 * 1024, preferredChunkSize), 4 * 1024 * 1024)
        self.macInstallId = macInstallId
        self.macSeed32 = macSeed32
        self.pinnedPhonePubKeyHex = pinnedPhonePubKeyHex
        self.targetProvider = targetProvider
        self.connections = Array(repeating: nil, count: max(1, min(16, poolSize)))
        self.deadFlags = Array(repeating: false, count: self.poolSize)
    }

    /// Opens all pool connections concurrently and performs HELLO on slot 0.
    public func connectAll() async throws {
        let count = poolSize
        try await withThrowingTaskGroup(of: (Int, SatConnection).self) { group in
            for i in 0..<count {
                group.addTask {
                    let conn = try await self.openAuthenticatedSlot()
                    return (i, conn)
                }
            }
            var opened: [Int: SatConnection] = [:]
            for try await (idx, conn) in group {
                opened[idx] = conn
            }
            acquireLock()
            for (idx, c) in opened {
                if idx < connections.count {
                    connections[idx]?.close()
                    connections[idx] = c
                    deadFlags[idx] = false
                }
            }
            releaseLock()
        }

        guard let first = connectionAt(0) else {
            throw SatError(code: StatusCode.disconnected, message: "Failed to open any connection to phone")
        }
        let h = try await first.hello(clientName: Host.current().localizedName ?? "Mac", maxChunk: negotiatedChunkSize)
        acquireLock()
        self.negotiatedChunkSize = h.maxChunk
        self.helloInfo = DeviceHelloInfo(maxChunkSize: h.maxChunk, deviceName: h.deviceName, modelId: h.modelId, androidRelease: h.androidRelease, apiLevel: h.apiLevel)
        releaseLock()
    }

    private func openAuthenticatedSlot() async throws -> SatConnection {
        let (endpoint, certHex) = try await targetProvider()
        let conn = try SatConnection(endpoint: endpoint, expectedCertSha256Hex: certHex, label: UUID().uuidString.prefix(8).description)
        try await conn.open(timeout: 12)
        try await conn.authenticate(macInstallId: macInstallId, macSeed32: macSeed32)
        if let pinned = pinnedPhonePubKeyHex, let verified = conn.verifiedPhonePublicKey {
            let actualHex = CryptoBox.bytesToHex(verified).lowercased()
            if actualHex != pinned.lowercased() {
                conn.close()
                throw SatError(code: StatusCode.auth, message: "Phone identity key does not match pinned pairing key!")
            }
        }
        return conn
    }

    private func connectionAt(_ idx: Int) -> SatConnection? {
        acquireLock(); defer { releaseLock() }
        guard idx < connections.count else { return nil }
        return connections[idx]
    }

    /// Picks a healthy pooled connection round-robin. Reconnects a dead slot on demand (coalesced).
    public func nextConnection() async throws -> SatConnection {
        for attempt in 0..<3 {
            acquireLock()
            var chosen: SatConnection? = nil
            for offset in 0..<connections.count {
                let i = (rrIndex + offset) % connections.count
                if let c = connections[i], !deadFlags[i] {
                    chosen = c
                    rrIndex = (i + 1) % connections.count
                    break
                }
            }
            releaseLock()

            if let c = chosen {
                return c
            }

            // Need to reconnect a slot
            let slotToFix: Int = lock.withLockValue {
                for i in 0..<connections.count where deadFlags[i] || connections[i] == nil {
                    deadFlags[i] = true // mark in-progress reconnect
                    return i
                }
                return 0
            }
            do {
                let fresh = try await openAuthenticatedSlot()
                acquireLock()
                connections[slotToFix]?.close()
                connections[slotToFix] = fresh
                deadFlags[slotToFix] = false
                releaseLock()
                return fresh
            } catch {
                acquireLock()
                deadFlags[slotToFix] = true
                releaseLock()
                if attempt == 2 { throw error }
                try await Task.sleep(nanoseconds: UInt64(500_000_000 * (attempt + 1)))
            }
        }
        throw SatError(code: StatusCode.disconnected, message: "Phone is unreachable")
    }

    private func acquireLock() { lock.lock() }
    private func releaseLock() { lock.unlock() }

    private func withPoolLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func run<T>(_ body: (SatConnection) async throws -> T) async throws -> T {
        let conn = try await nextConnection()
        do {
            return try await body(conn)
        } catch let err as SatError where err.code == StatusCode.disconnected || err.code == StatusCode.timedout {
            markPossiblyDead(conn)
            throw err
        } catch {
            throw error
        }
    }

    private func markPossiblyDead(_ conn: SatConnection) {
        acquireLock()
        for i in 0..<connections.count where connections[i] === conn {
            deadFlags[i] = true
        }
        releaseLock()
    }

    public func closeAll() {
        acquireLock()
        let cs = connections.compactMap { $0 }
        connections = Array(repeating: nil, count: connections.count)
        for i in 0..<deadFlags.count { deadFlags[i] = true }
        releaseLock()
        for c in cs { c.close() }
    }

    // -------------------------------------------------------------------------
    // High-level typed RPCs
    // -------------------------------------------------------------------------

    public func statfs() async throws -> StatFsInfo {
        try await run { conn in
            let d = try await conn.sendFrame(opcode: Op.statfs, payload: Data(), timeout: 10)
            let r = try ByteReader(d).statusOrThrow()
            let total = try r.u64()
            let avail = try r.u64()
            let bsize = try r.u32()
            _ = try r.u32()
            return StatFsInfo(totalBytes: total, availBytes: avail, blockSize: bsize)
        }
    }

    public func stat(_ path: String) async throws -> EntryInfo {
        try await run { conn in
            let w = ByteWriter(); w.string(path)
            let d = try await conn.sendFrame(opcode: Op.stat, payload: w.toData(), timeout: 12)
            return try EntryInfo(reader: ByteReader(d).statusOrThrow())
        }
    }

    public func readdirPage(_ path: String, offsetIndex: Int, maxCount: Int) async throws -> (entries: [EntryInfo], hasMore: Bool, nextOffset: Int) {
        try await run { conn in
            let w = ByteWriter()
            w.string(path)
            w.u32(UInt32(max(0, offsetIndex)))
            w.u32(UInt32(maxCount))
            let d = try await conn.sendFrame(opcode: Op.readdir, payload: w.toData(), timeout: 20)
            let r = try ByteReader(d).statusOrThrow()
            let count = Int(try r.u32())
            var arr: [EntryInfo] = []
            arr.reserveCapacity(min(count, 16384))
            for _ in 0..<count { arr.append(try EntryInfo(reader: r)) }
            let more = try r.bool()
            let next = Int(try r.u32())
            return (arr, more, next)
        }
    }

    public func readdirAll(_ path: String) async throws -> [EntryInfo] {
        var result: [EntryInfo] = []
        var offset = 0
        while true {
            let (page, hasMore, next) = try await readdirPage(path, offsetIndex: offset, maxCount: 4096)
            result.append(contentsOf: page)
            if !hasMore || page.isEmpty { break }
            offset = next
            if offset > 1_000_000 { break } // hard safety bound
        }
        return result
    }

    public func open(path: String, darwinFlags: Int32, conflictPolicy: ConflictPolicy = .fail) async throws -> (handleId: UInt64, info: EntryInfo, actualPath: String) {
        let acc = Int32(darwinFlags & Darwin.O_ACCMODE)
        var mode: UInt32 = 0
        if acc != Int32(Darwin.O_RDONLY) { mode |= OpenFlag.write }
        if (darwinFlags & Darwin.O_TRUNC) != 0 { mode |= OpenFlag.truncate }
        if (darwinFlags & Darwin.O_CREAT) != 0 { mode |= OpenFlag.create }
        if (darwinFlags & Darwin.O_EXCL) != 0 { mode |= OpenFlag.exclusive }
        if (darwinFlags & Darwin.O_APPEND) != 0 { mode |= OpenFlag.append }

        return try await run { conn in
            let w = ByteWriter()
            w.string(path)
            w.u32(mode)
            w.u32(conflictPolicy.rawValue)
            let d = try await conn.sendFrame(opcode: Op.openFile, payload: w.toData(), timeout: 60)
            let r = try ByteReader(d).statusOrThrow()
            let handle = try r.u64()
            let info = try EntryInfo(reader: r)
            let actualPath = try r.string()
            return (handle, info, actualPath)
        }
    }

    public func create(path: String, isDir: Bool, darwinFlags: Int32 = 0, conflictPolicy: ConflictPolicy) async throws -> (handleId: UInt64, info: EntryInfo, actualPath: String) {
        if isDir {
            let (info, p) = try await mkdir(path, conflictPolicy: conflictPolicy)
            return (0, info, p)
        }
        var mode = darwinFlags
        mode |= Darwin.O_CREAT | Darwin.O_WRONLY
        return try await open(path: path, darwinFlags: mode, conflictPolicy: conflictPolicy)
    }

    public func read(handleId: UInt64, offset: UInt64, count: Int, into buffer: UnsafeMutableRawPointer) async throws -> Int {
        let bounded = min(count, negotiatedChunkSize, 4 * 1024 * 1024)
        if bounded <= 0 { return 0 }
        return try await run { conn in
            let w = ByteWriter()
            w.u64(handleId)
            w.u64(offset)
            w.u32(UInt32(bounded))
            let d = try await conn.sendFrame(opcode: Op.read, payload: w.toData(), timeout: 60)
            let r = try ByteReader(d).statusOrThrow()
            let n = Int(try r.u32())
            if n <= 0 { return 0 }
            if n > bounded { throw SatError(code: StatusCode.io, message: "Server returned more bytes than requested") }
            try r.rawInto(buffer, count: n)
            return n
        }
    }

    /// High-level slice read returning Data (used by Transfer Engine).
    public func readData(handleId: UInt64, offset: UInt64, count: Int) async throws -> Data {
        let bounded = min(count, negotiatedChunkSize, 4 * 1024 * 1024)
        if bounded <= 0 { return Data() }
        return try await run { conn in
            let w = ByteWriter()
            w.u64(handleId)
            w.u64(offset)
            w.u32(UInt32(bounded))
            let d = try await conn.sendFrame(opcode: Op.read, payload: w.toData(), timeout: 60)
            let r = try ByteReader(d).statusOrThrow()
            let n = Int(try r.u32())
            return try r.raw(n)
        }
    }

    public func write(handleId: UInt64, offset: UInt64, data: Data) async throws -> Int {
        let maxSlice = min(negotiatedChunkSize, 4 * 1024 * 1024)
        if data.count > maxSlice {
            var total = 0
            var cursor = 0
            while cursor < data.count {
                let end = min(data.count, cursor + maxSlice)
                let slice = data.subdata(in: cursor..<end)
                let n = try await writeChunk(handleId: handleId, offset: offset + UInt64(total), slice: slice)
                total += n
                cursor += n
            }
            return total
        }
        return try await writeChunk(handleId: handleId, offset: offset, slice: data)
    }

    private func writeChunk(handleId: UInt64, offset: UInt64, slice: Data) async throws -> Int {
        try await run { conn in
            let w = ByteWriter()
            w.u64(handleId)
            w.u64(offset)
            w.u32(UInt32(slice.count))
            w.raw(slice)
            let d = try await conn.sendFrame(opcode: Op.write, payload: w.toData(), timeout: 90)
            let r = try ByteReader(d).statusOrThrow()
            let n = try r.u64()
            return Int(n)
        }
    }

    public func flush(handleId: UInt64) async throws -> EntryInfo {
        try await run { conn in
            let w = ByteWriter(); w.u64(handleId); w.bool(true)
            let d = try await conn.sendFrame(opcode: Op.flush, payload: w.toData(), timeout: 120)
            return try EntryInfo(reader: ByteReader(d).statusOrThrow())
        }
    }

    @discardableResult
    public func release(handleId: UInt64, commit: Bool) async throws -> EntryInfo? {
        try await run { conn in
            let w = ByteWriter(); w.u64(handleId); w.bool(commit)
            let d = try await conn.sendFrame(opcode: Op.release, payload: w.toData(), timeout: 120)
            let r = try ByteReader(d).statusOrThrow()
            return try EntryInfo(reader: r)
        }
    }

    public func unlink(_ path: String) async throws {
        try await run { conn in
            let w = ByteWriter(); w.string(path)
            let d = try await conn.sendFrame(opcode: Op.unlink, payload: w.toData(), timeout: 30)
            _ = try ByteReader(d).statusOrThrow()
        }
    }

    public func mkdir(_ path: String, conflictPolicy: ConflictPolicy = .fail) async throws -> (EntryInfo, String) {
        try await run { conn in
            let w = ByteWriter(); w.string(path); w.u32(conflictPolicy.rawValue)
            let d = try await conn.sendFrame(opcode: Op.mkdir, payload: w.toData(), timeout: 30)
            let r = try ByteReader(d).statusOrThrow()
            return try (EntryInfo(reader: r), r.string())
        }
    }

    public func rmdir(_ path: String) async throws {
        try await run { conn in
            let w = ByteWriter(); w.string(path)
            let d = try await conn.sendFrame(opcode: Op.rmdir, payload: w.toData(), timeout: 30)
            _ = try ByteReader(d).statusOrThrow()
        }
    }

    public func rename(_ oldPath: String, _ newPath: String, flags: UInt32) async throws -> EntryInfo {
        try await run { conn in
            let w = ByteWriter(); w.string(oldPath); w.string(newPath); w.u32(flags)
            let d = try await conn.sendFrame(opcode: Op.rename, payload: w.toData(), timeout: 180)
            return try EntryInfo(reader: ByteReader(d).statusOrThrow())
        }
    }

    public func setattr(path: String, mask: UInt32, size: UInt64, mtimeMs: Int64, mode: UInt32, handleId: UInt64) async throws -> EntryInfo {
        try await run { conn in
            let w = ByteWriter()
            w.string(path); w.u32(mask); w.u64(size); w.i64(mtimeMs); w.u32(mode); w.u64(handleId)
            let d = try await conn.sendFrame(opcode: Op.setattr, payload: w.toData(), timeout: 30)
            return try EntryInfo(reader: ByteReader(d).statusOrThrow())
        }
    }

    public func hash(_ path: String) async throws -> (size: UInt64, sha256: Data) {
        // Hash of multi-GB files on phone flash takes time: allow 600s
        let conn = try await nextConnection()
        do {
            let w = ByteWriter(); w.string(path)
            let d = try await conn.sendFrame(opcode: Op.hash, payload: w.toData(), timeout: 600)
            let r = try ByteReader(d).statusOrThrow()
            let size = try r.u64()
            let sha = try r.bytes(maxLen: 64)
            return (size, sha)
        } catch {
            markPossiblyDead(conn)
            throw error
        }
    }

    public func access(_ path: String, mode: UInt32) async throws {
        try await run { conn in
            let w = ByteWriter(); w.string(path); w.u32(mode)
            let d = try await conn.sendFrame(opcode: Op.access, payload: w.toData(), timeout: 10)
            _ = try ByteReader(d).statusOrThrow()
        }
    }

    // Resumable transfer RPCs -------------------------------------------------

    public func xferStart(destPath: String, totalSize: UInt64, sha256: Data?, policy: ConflictPolicy) async throws -> (resumeOffset: UInt64, token: String, actualDestPath: String, skipped: Bool) {
        try await run { conn in
            let w = ByteWriter()
            w.string(destPath); w.u64(totalSize)
            if let s = sha256, s.count == 32 { w.bytes(s) } else { w.bytes(Data()) }
            w.u32(policy.rawValue)
            let d = try await conn.sendFrame(opcode: Op.xferStart, payload: w.toData(), timeout: 30)
            let r = try ByteReader(d).statusOrThrow()
            let off = try r.u64()
            let token = try r.string()
            let actual = try r.string()
            let skipped = try r.bool()
            return (off, token, actual, skipped)
        }
    }

    public func xferWrite(token: String, offset: UInt64, data: Data) async throws -> UInt64 {
        try await run { conn in
            let w = ByteWriter()
            w.string(token); w.u64(offset); w.u32(UInt32(data.count)); w.raw(data)
            let d = try await conn.sendFrame(opcode: Op.xferWrite, payload: w.toData(), timeout: 90)
            let r = try ByteReader(d).statusOrThrow()
            return try r.u64()
        }
    }

    public func xferCommit(token: String) async throws -> (EntryInfo, String) {
        try await run { conn in
            let w = ByteWriter(); w.string(token)
            let d = try await conn.sendFrame(opcode: Op.xferCommit, payload: w.toData(), timeout: 600)
            let r = try ByteReader(d).statusOrThrow()
            return try (EntryInfo(reader: r), r.string())
        }
    }

    public func xferAbort(token: String) async throws {
        try await run { conn in
            let w = ByteWriter(); w.string(token)
            let d = try await conn.sendFrame(opcode: Op.xferAbort, payload: w.toData(), timeout: 15)
            _ = try ByteReader(d).statusOrThrow()
        }
    }
}

private extension NSLock {
    func withLockValue<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}
