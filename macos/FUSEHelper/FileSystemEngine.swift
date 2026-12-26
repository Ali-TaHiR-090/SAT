import Foundation
import Darwin
import SATCore

/// High-performance FUSE filesystem engine bridging libfuse callbacks to SatClientPool.
/// Handles:
///  - Stable inode mapping & path-based RPCs
///  - TTL attribute & directory caches with immediate write-invalidation and readdir metadata prefetch
///  - Staged write coordination and abort-on-error safety (partial/failed writes never overwrite user files)
///  - FSKit short-read/zero-read protection (never returns 0 bytes inside known file size; returns -EIO on mismatch)
///  - Live I/O activity tracking (byte counts, throughput) reported to SAT.app
public final class FileSystemEngine: @unchecked Sendable {

    private let pool: SatClientPool
    private let cacheTtlMs: Int64
    private let out = JsonLineOutput()
    private let lock = NSRecursiveLock()

    private struct CachedAttr {
        var info: EntryInfo
        var fetchedAtMs: Int64
    }

    private struct CachedDir {
        var entries: [EntryInfo]
        var fetchedAtMs: Int64
    }

    private struct HandleState {
        var path: String
        var isWritable: Bool
        var knownSize: UInt64
        var hadError: Bool
    }

    private var attrCache: [String: CachedAttr] = [:]
    private var dirCache: [String: CachedDir] = [:]
    private var handles: [UInt64: HandleState] = [:]
    private var writeBuffers: [UInt64: (baseOffset: UInt64, data: Data)] = [:]
    private let writeCoalesceBytes = 2 * 1024 * 1024 // coalesce sequential small writes into 2 MiB RPCs

    private var pathToIno: [String: UInt64] = ["/": 1]
    private var inoToPath: [UInt64: String] = [1: "/"]
    private var nextIno: UInt64 = 2
    private var diagCounts: [String: Int] = [:]
    private var lastDiagCounts: [String: Int] = [:]
    private var lastDiagMs: Int64 = 0
    private func bumpDiag(_ k: String) {
        lockSync { diagCounts[k, default: 0] += 1 }
    }

    // Activity tracking for Transfer UI
    private var windowEvents: [(ms: Int64, bytes: Int64)] = []
    private var activeIo: [String: (path: String, direction: String, done: Int64, total: Int64, lastMs: Int64)] = [:]

    init(pool: SatClientPool, cacheTtlSeconds: Double) {
        self.pool = pool
        self.cacheTtlMs = Int64(max(0, cacheTtlSeconds) * 1000)
    }

    private func logOpErr(_ op: String, path: String, code: Int32, msg: String) {
        let line = "[satfs-err] \(op) path=\(path) code=\(code) msg=\(msg)\n"
        FileHandle.standardError.write(Data(line.utf8))
    }

    private func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    private func lockSync<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    // MARK: - Inode mapping

    private func ino(for path: String) -> UInt64 {
        lockSync {
            let p = canonicalPath(path)
            if let existing = pathToIno[p] { return existing }
            let i = nextIno
            nextIno &+= 1
            pathToIno[p] = i
            inoToPath[i] = p
            return i
        }
    }

    private func canonicalPath(_ p: String) -> String {
        let segs = p.split(separator: "/", omittingEmptySubsequences: true)
        return segs.isEmpty ? "/" : "/" + segs.joined(separator: "/")
    }

    private func cachePutAttr(_ info: EntryInfo, forPath path: String) {
        let p = canonicalPath(path)
        lockSync {
            attrCache[p] = CachedAttr(info: info, fetchedAtMs: nowMs())
        }
    }

    private func invalidateParentOf(_ canonical: String) {
        let (parent, _) = PathUtil.parentAndName(canonical)
        lockSync {
            dirCache.removeValue(forKey: parent)
        }
    }

    private func invalidateCachesUnder(_ canonical: String) {
        lockSync {
            let prefix = canonical == "/" ? "/" : canonical + "/"
            attrCache = attrCache.filter { $0.key != canonical && !$0.key.hasPrefix(prefix) }
            dirCache = dirCache.filter { $0.key != canonical && !$0.key.hasPrefix(prefix) }
        }
    }

    // MARK: - Sync bridge from C pthreads to Swift async

    private func runSync<T>(timeout: TimeInterval = 130, _ work: @escaping () async throws -> T) -> Result<T, SatError> {
        let sem = DispatchSemaphore(value: 0)
        let box = ResultBox<T>()
        Task.detached(priority: .userInitiated) {
            do {
                let value = try await work()
                box.store(.success(value))
            } catch {
                box.store(.failure(SatError.from(error)))
            }
            sem.signal()
        }
        let waitResult = sem.wait(timeout: .now() + timeout)
        if waitResult == .timedOut {
            return .failure(SatError(code: StatusCode.timedout, message: "Filesystem operation timed out after \(Int(timeout))s"))
        }
        return box.load() ?? .failure(SatError(code: StatusCode.io, message: "Missing operation result"))
    }

    var onMountedCallback: (() -> Void)?

    // MARK: - C callbacks (called on libfuse pthreads — never block Swift cooperative pool)

    nonisolated static func buildOps(ctx: UnsafeMutableRawPointer, engine: FileSystemEngine) -> SatFuseOps {
        var ops = SatFuseOps()
        ops.ctx = ctx

        ops.getattr = { rawCtx, pathC, outAttr in
            guard let rawCtx = rawCtx, let pathC = pathC, let outAttr = outAttr else { return -EINVAL }
            let engine = Unmanaged<FileSystemEngine>.fromOpaque(rawCtx).takeUnretainedValue()
            engine.bumpDiag("cb_getattr")
            let path = PathUtil.canonical(String(cString: pathC))
            return engine.handleGetattr(path: path, out: outAttr)
        }

        ops.readdir = { rawCtx, pathC, offsetCookie, fillCtx, fillFn in
            guard let rawCtx = rawCtx, let pathC = pathC, let fillFn = fillFn else { return -EINVAL }
            let engine = Unmanaged<FileSystemEngine>.fromOpaque(rawCtx).takeUnretainedValue()
            engine.bumpDiag("cb_readdir")
            let path = PathUtil.canonical(String(cString: pathC))
            let wrapper: (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, UnsafePointer<SatAttr>?, Int64) -> Int32 = { fc, namePtr, attrPtr, cookie in
                return fillFn(fc, namePtr.map { UnsafeMutablePointer<CChar>(mutating: $0) }, attrPtr, cookie)
            }
            return engine.handleReaddir(path: path, offsetCookie: offsetCookie, fillCtx: fillCtx, fillFn: wrapper)
        }

        ops.open = { rawCtx, pathC, flags, outHandle in
            guard let rawCtx = rawCtx, let pathC = pathC, let outHandle = outHandle else { return -EINVAL }
            let engine = Unmanaged<FileSystemEngine>.fromOpaque(rawCtx).takeUnretainedValue()
            engine.bumpDiag("cb_open")
            let path = PathUtil.canonical(String(cString: pathC))
            return engine.handleOpen(path: path, flags: Int32(flags), outHandle: outHandle)
        }

        ops.create = { rawCtx, pathC, _, flags, outHandle in
            guard let rawCtx = rawCtx, let pathC = pathC, let outHandle = outHandle else { return -EINVAL }
            let engine = Unmanaged<FileSystemEngine>.fromOpaque(rawCtx).takeUnretainedValue()
            let path = PathUtil.canonical(String(cString: pathC))
            return engine.handleCreate(path: path, flags: Int32(flags), outHandle: outHandle)
        }

        ops.read = { rawCtx, _, handle, buf, size, offset in
            guard let rawCtx = rawCtx, let buf = buf else { return -EINVAL }
            let engine = Unmanaged<FileSystemEngine>.fromOpaque(rawCtx).takeUnretainedValue()
            return engine.handleRead(handle: handle, buf: buf, size: size, offset: offset)
        }

        ops.write = { rawCtx, _, handle, buf, size, offset in
            guard let rawCtx = rawCtx, let buf = buf else { return -EINVAL }
            let engine = Unmanaged<FileSystemEngine>.fromOpaque(rawCtx).takeUnretainedValue()
            return engine.handleWrite(handle: handle, buf: buf, size: size, offset: offset)
        }

        ops.flush = { rawCtx, _, handle in
            guard let rawCtx = rawCtx else { return -EINVAL }
            let engine = Unmanaged<FileSystemEngine>.fromOpaque(rawCtx).takeUnretainedValue()
            return engine.handleFlush(handle: handle)
        }

        ops.release = { rawCtx, _, handle, commit in
            guard let rawCtx = rawCtx else { return -EINVAL }
            let engine = Unmanaged<FileSystemEngine>.fromOpaque(rawCtx).takeUnretainedValue()
            return engine.handleRelease(handle: handle, commit: commit != 0)
        }

        ops.fsync = { rawCtx, _, _, handle in
            guard let rawCtx = rawCtx else { return -EINVAL }
            let engine = Unmanaged<FileSystemEngine>.fromOpaque(rawCtx).takeUnretainedValue()
            return engine.handleFlush(handle: handle, returnAttr: false)
        }

        ops.unlink = { rawCtx, pathC in
            guard let rawCtx = rawCtx, let pathC = pathC else { return -EINVAL }
            let engine = Unmanaged<FileSystemEngine>.fromOpaque(rawCtx).takeUnretainedValue()
            return engine.handleUnlink(path: PathUtil.canonical(String(cString: pathC)))
        }

        ops.mkdir = { rawCtx, pathC, _ in
            guard let rawCtx = rawCtx, let pathC = pathC else { return -EINVAL }
            let engine = Unmanaged<FileSystemEngine>.fromOpaque(rawCtx).takeUnretainedValue()
            return engine.handleMkdir(path: PathUtil.canonical(String(cString: pathC)))
        }

        ops.rmdir = { rawCtx, pathC in
            guard let rawCtx = rawCtx, let pathC = pathC else { return -EINVAL }
            let engine = Unmanaged<FileSystemEngine>.fromOpaque(rawCtx).takeUnretainedValue()
            return engine.handleRmdir(path: PathUtil.canonical(String(cString: pathC)))
        }

        ops.rename = { rawCtx, oldC, newC, flags in
            guard let rawCtx = rawCtx, let oldC = oldC, let newC = newC else { return -EINVAL }
            let engine = Unmanaged<FileSystemEngine>.fromOpaque(rawCtx).takeUnretainedValue()
            return engine.handleRename(
                oldPath: PathUtil.canonical(String(cString: oldC)),
                newPath: PathUtil.canonical(String(cString: newC)),
                flags: UInt32(flags)
            )
        }

        ops.setattr = { rawCtx, pathC, mask, size, mtimeMs, mode, handle, outAttr in
            guard let rawCtx = rawCtx, let pathC = pathC, let outAttr = outAttr else { return -EINVAL }
            let engine = Unmanaged<FileSystemEngine>.fromOpaque(rawCtx).takeUnretainedValue()
            return engine.handleSetattr(
                path: PathUtil.canonical(String(cString: pathC)),
                mask: UInt32(mask),
                size: size,
                mtimeMs: mtimeMs,
                mode: mode,
                handle: handle,
                out: outAttr
            )
        }

        ops.statfs = { rawCtx, outTotal, outAvail, outBsize, outNmax in
            guard let rawCtx = rawCtx, let outTotal = outTotal, let outAvail = outAvail, let outBsize = outBsize, let outNmax = outNmax else { return -EINVAL }
            let engine = Unmanaged<FileSystemEngine>.fromOpaque(rawCtx).takeUnretainedValue()
            engine.bumpDiag("cb_statfs")
            return engine.handleStatfs(total: outTotal, avail: outAvail, bsize: outBsize, nmax: outNmax)
        }

        ops.access = { rawCtx, pathC, mode in
            guard let rawCtx = rawCtx, let pathC = pathC else { return -EINVAL }
            let engine = Unmanaged<FileSystemEngine>.fromOpaque(rawCtx).takeUnretainedValue()
            engine.bumpDiag("cb_access")
            let path = PathUtil.canonical(String(cString: pathC))
            // Root or dot directories always accessible if volume mounted
            return engine.handleAccess(path: path, mode: Int32(mode))
        }

        ops.mounted = { rawCtx in
            guard let rawCtx = rawCtx else { return -EINVAL }
            let engine = Unmanaged<FileSystemEngine>.fromOpaque(rawCtx).takeUnretainedValue()
            return engine.handleMounted()
        }

        ops.loopEnded = { rawCtx in
            guard let rawCtx = rawCtx else { return }
            let engine = Unmanaged<FileSystemEngine>.fromOpaque(rawCtx).takeUnretainedValue()
            engine.handleLoopEnded()
        }

        return ops
    }

    // MARK: - Operation implementations

    private func handleGetattr(path: String, out: UnsafeMutablePointer<SatAttr>) -> Int32 {
        let now = nowMs()
        if cacheTtlMs > 0 {
            let cached = lockSync { attrCache[path] }
            if let c = cached, now - c.fetchedAtMs < cacheTtlMs {
                bumpDiag("getattr_hit")
                // Check open write handle size override (file currently open for write & staged)
                let knownSizeOverride = openWriteSizeOverride(for: path)
                var info = c.info
                if let override = knownSizeOverride, !info.isDir { info.size = override }
                out.pointee = PathUtil.attrFor(info, ino: ino(for: path))
                return 0
            }
        }

        var statRes = runSync(timeout: 20, { try await self.pool.stat(path) })
        if case .failure(let e) = statRes, e.code == StatusCode.noent, openWriteSizeOverride(for: path) == nil {
            // If phone-side change made our positive cached entry stale, evict and retry once with fresh state
            let hadCached = lockSync { attrCache[path] != nil || dirCache[PathUtil.parentAndName(path).parent] != nil }
            if hadCached {
                lockSync { attrCache.removeValue(forKey: path) }
                invalidateParentOf(path)
                statRes = runSync(timeout: 20, { try await self.pool.stat(path) })
            }
        }
        switch statRes {
        case .success(let info):
            cachePutAttr(info, forPath: path)
            var finalInfo = info
            if let override = openWriteSizeOverride(for: path), !info.isDir { finalInfo.size = override }
            out.pointee = PathUtil.attrFor(finalInfo, ino: ino(for: path))
            return 0
        case .failure(let e):
            if e.code != StatusCode.noent {
                logOpErr("GETATTR", path: path, code: e.code, msg: e.messageText)
            }
            return -e.posixErrno
        }
    }

    private func openWriteSizeOverride(for canonicalPath: String) -> UInt64? {
        lockSync {
            for (_, st) in handles where st.isWritable && !st.hadError && st.path == canonicalPath {
                return st.knownSize
            }
            return nil
        }
    }

    private func openWriteEntryInfo(for canonicalPath: String) -> EntryInfo? {
        lockSync {
            for (_, st) in handles where st.isWritable && st.path == canonicalPath {
                return EntryInfo(name: (canonicalPath as NSString).lastPathComponent, kind: EntryKind.file, size: st.knownSize, mtimeMs: nowMs(), mode: defaultFileMode)
            }
            return nil
        }
    }

    private func handleReaddir(path: String, offsetCookie: Int64,
                               fillCtx: UnsafeMutableRawPointer?,
                               fillFn: (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, UnsafePointer<SatAttr>?, Int64) -> Int32) -> Int32 {
        // Cookie convention: cookie = 0 on first call (start index 0); item at index i uses cookie (i + 1);
        // FUSE passes the last returned cookie as offset on subsequent pages → start index = offsetCookie.
        let startIndex = max(0, Int(offsetCookie))

        var entries: [EntryInfo]
        let now = nowMs()
        let cached: CachedDir? = lockSync { dirCache[path] }
        if let c = cached, cacheTtlMs > 0, now - c.fetchedAtMs < cacheTtlMs {
            entries = c.entries
        } else {
            switch runSync(timeout: 40, { try await self.pool.readdirAll(path) }) {
            case .success(let list):
                entries = list
                lockSync {
                    dirCache[path] = CachedDir(entries: list, fetchedAtMs: nowMs())
                    // Metadata prefetch: populate attr cache for every child in this listing!
                    for child in list {
                        let childPath = PathUtil.join(path, child.name)
                        attrCache[childPath] = CachedAttr(info: child, fetchedAtMs: nowMs())
                        _ = ino(for: childPath)
                    }
                }
            case .failure(let e):
                return -e.posixErrno
            }
        }

        if startIndex >= entries.count { return 0 }
        for i in startIndex..<entries.count {
            let e = entries[i]
            let childPath = PathUtil.join(path, e.name)
            var attr = PathUtil.attrFor(e, ino: ino(for: childPath))
            let nextCookie = Int64(i + 1)
            let stop = e.name.withCString { namePtr -> Int32 in
                withUnsafePointer(to: &attr) { attrPtr in
                    fillFn(fillCtx, namePtr, attrPtr, nextCookie)
                }
            }
            if stop != 0 { break }
        }
        return 0
    }

    private func handleOpen(path: String, flags: Int32, outHandle: UnsafeMutablePointer<UInt64>) -> Int32 {
        let isWrite = (flags & Int32(O_ACCMODE)) != Int32(O_RDONLY)
        switch runSync(timeout: 60, { try await self.pool.open(path: path, darwinFlags: flags, conflictPolicy: .fail) }) {
        case .success(let (handleId, info, actualPath)):
            let knownSize = (isWrite && (flags & Int32(O_TRUNC)) != 0) ? 0 : info.size
            lockSync {
                handles[handleId] = HandleState(path: PathUtil.canonical(actualPath), isWritable: isWrite, knownSize: knownSize, hadError: false)
            }
            cachePutAttr(EntryInfo(name: info.name, kind: info.kind, size: knownSize, mtimeMs: info.mtimeMs, mode: info.mode), forPath: PathUtil.canonical(actualPath))
            outHandle.pointee = handleId
            return 0
        case .failure(let e):
            if isWrite || e.code != StatusCode.noent {
                logOpErr("OPEN", path: path, code: e.code, msg: e.messageText)
            }
            return -e.posixErrno
        }
    }

    private func handleCreate(path: String, flags: Int32, outHandle: UnsafeMutablePointer<UInt64>) -> Int32 {
        switch runSync(timeout: 60, { try await self.pool.open(path: path, darwinFlags: flags | Int32(O_CREAT), conflictPolicy: .fail) }) {
        case .success(let (handleId, info, actualPath)):
            let knownSize = info.size
            lockSync {
                handles[handleId] = HandleState(path: PathUtil.canonical(actualPath), isWritable: true, knownSize: knownSize, hadError: false)
            }
            cachePutAttr(info, forPath: PathUtil.canonical(actualPath))
            invalidateParentOf(PathUtil.canonical(actualPath))
            outHandle.pointee = handleId
            return 0
        case .failure(let e):
            logOpErr("CREATE", path: path, code: e.code, msg: e.messageText)
            return -e.posixErrno
        }
    }

    private func handleRead(handle: UInt64, buf: UnsafeMutableRawPointer, size: Int, offset: Int64) -> Int32 {
        guard offset >= 0, size >= 0 else { return -EINVAL }
        let state = lockSync { handles[handle] }
        // Compute expected minimum bytes based on last known size to protect against FSKit short/0-read padding.
        let knownSize = state?.knownSize
        let requested: Int = {
            guard let ks = knownSize else { return size }
            if UInt64(offset) >= ks { return 0 }
            let diff = ks - UInt64(offset)
            return Int(min(UInt64(size), diff))
        }()
        if requested == 0 { return 0 }

        var totalRead = 0
        // Read requested bytes in negotiated chunks
        while totalRead < requested {
            let chunkWant = min(size - totalRead, pool.negotiatedChunkSize)
            let readResult = runSync(timeout: 90, { try await self.pool.read(handleId: handle, offset: UInt64(offset) + UInt64(totalRead), count: chunkWant, into: buf.advanced(by: totalRead)) })
            switch readResult {
            case .success(let n):
                if n <= 0 { break }
                totalRead += n
            case .failure(let e):
                if state?.isWritable == true {
                    lockSync { if handles[handle] != nil { handles[handle]!.hadError = true } }
                }
                return -e.posixErrno
            }
        }

        if totalRead < requested {
            // File shrunk on phone behind our back — do not return a short/0 read that FSKit would pad with garbage.
            // Refresh known size so future stat/read sees new EOF and return -EIO to caller safely.
            let newSize = UInt64(offset) + UInt64(totalRead)
            lockSync {
                if var st = handles[handle] {
                    st.knownSize = newSize
                    handles[handle] = st
                }
                if var c = attrCache[PathUtil.canonical(state?.path ?? "")] {
                    c.info.size = newSize
                    c.fetchedAtMs = nowMs()
                    attrCache[PathUtil.canonical(state?.path ?? "")] = c
                }
            }
            return -EIO
        }

        // Update activity stats
        if totalRead > 0 {
            let p = state?.path ?? "file"
            recordActivity(path: p, direction: "download", deltaBytes: Int64(totalRead), totalSize: Int64(knownSize ?? UInt64(totalRead)))
        }
        return Int32(totalRead)
    }

    private func handleWrite(handle: UInt64, buf: UnsafeRawPointer, size: Int, offset: Int64) -> Int32 {
        guard offset >= 0, size >= 0 else { return -EINVAL }
        // Split very large FUSE writes into <= negotiated chunk slices
        if size > pool.negotiatedChunkSize {
            var done = 0
            while done < size {
                let sliceN = min(size - done, pool.negotiatedChunkSize)
                let n = handleWrite(handle: handle, buf: buf.advanced(by: done), size: sliceN, offset: offset + Int64(done))
                if n < 0 { return n }
                done += Int(n)
            }
            return Int32(size)
        }

        let newData = Data(bytes: buf, count: size)
        let uOffset = UInt64(offset)
        let state = lockSync { handles[handle] }
        if state?.isWritable != true {
            return -EBADF
        }
        if state?.hadError == true {
            return -EIO
        }

        // Append to coalescing buffer for sequential small writes, or flush on non-contiguous write
        var toSend: [(off: UInt64, data: Data)] = []
        lockSync {
            if size >= writeCoalesceBytes / 2 {
                // Large writes (>=1 MiB) go straight to network without extra buffering
                if let existing = writeBuffers.removeValue(forKey: handle), !existing.data.isEmpty {
                    toSend.append((existing.baseOffset, existing.data))
                }
                toSend.append((uOffset, newData))
            } else if var cur = writeBuffers[handle] {
                let curEnd = cur.baseOffset + UInt64(cur.data.count)
                if curEnd == uOffset && cur.data.count + size <= writeCoalesceBytes {
                    cur.data.append(newData)
                    writeBuffers[handle] = cur
                    if cur.data.count >= writeCoalesceBytes {
                        writeBuffers.removeValue(forKey: handle)
                        toSend.append((cur.baseOffset, cur.data))
                    }
                } else {
                    // Non-contiguous or full buffer: flush old, start new
                    if !cur.data.isEmpty { toSend.append((cur.baseOffset, cur.data)) }
                    writeBuffers[handle] = (uOffset, newData)
                }
            } else {
                writeBuffers[handle] = (uOffset, newData)
            }

            // Bound total memory used by write buffers: keep at most ~16 active buffers (<=32 MiB total)
            if writeBuffers.count > 16, let oldestKey = writeBuffers.keys.first(where: { $0 != handle }), let old = writeBuffers.removeValue(forKey: oldestKey) {
                toSend.append((old.baseOffset, old.data))
            }

            // Update logical size immediately (POSIX write updates file size right away for fstat)
            if var st = handles[handle] {
                st.knownSize = max(st.knownSize, uOffset + UInt64(size))
                handles[handle] = st
            }
        }

        for item in toSend {
            let sendRes = runSync(timeout: 120) { try await self.pool.write(handleId: handle, offset: item.off, data: item.data) }
            switch sendRes {
            case .success(let written):
                recordActivity(path: state?.path ?? "file", direction: "upload", deltaBytes: Int64(written), totalSize: Int64(max(Int64(item.off + UInt64(written)), state.map { Int64($0.knownSize) } ?? Int64(written))))
            case .failure(let e):
                logOpErr("WRITE", path: state?.path ?? "\(handle)", code: e.code, msg: e.messageText)
                lockSync { if handles[handle] != nil { handles[handle]!.hadError = true } }
                return -e.posixErrno
            }
        }
        return Int32(size)
    }

    /// Flushes any buffered unwritten chunks for handle to the phone. Must be called before flush/fsync/release.
    private func drainWriteBuffer(handle: UInt64) -> Int32 {
        let pending = lockSync { writeBuffers.removeValue(forKey: handle) }
        guard let p = pending, !p.data.isEmpty else { return 0 }
        let st = lockSync { handles[handle] }
        switch runSync(timeout: 120, { try await self.pool.write(handleId: handle, offset: p.baseOffset, data: p.data) }) {
        case .success(let written):
            recordActivity(path: st?.path ?? "file", direction: "upload", deltaBytes: Int64(written), totalSize: Int64(st?.knownSize ?? UInt64(written)))
            return 0
        case .failure(let e):
            logOpErr("WRITE-FLUSHBUF", path: st?.path ?? "\(handle)", code: e.code, msg: e.messageText)
            lockSync { if handles[handle] != nil { handles[handle]!.hadError = true } }
            return -e.posixErrno
        }
    }

    @discardableResult
    private func handleFlush(handle: Int, returnAttr: Bool = false) -> Int32 {
        return handleFlush(handle: UInt64(handle), returnAttr: returnAttr)
    }

    private func handleFlush(handle: UInt64, returnAttr: Bool = false) -> Int32 {
        let st = lockSync { handles[handle] }
        if st?.isWritable != true { return 0 }
        if st?.hadError == true { return -EIO }
        let drainRc = drainWriteBuffer(handle: handle)
        if drainRc != 0 { return drainRc }
        switch runSync(timeout: 120, { try await self.pool.flush(handleId: handle) }) {
        case .success(let info):
            lockSync { attrCache.removeValue(forKey: PathUtil.canonical(st?.path ?? "")) }
            _ = info
            return 0
        case .failure(let e):
            lockSync { if handles[handle] != nil { handles[handle]!.hadError = true } }
            return -e.posixErrno
        }
    }

    private func handleRelease(handle: UInt64, commit: Bool) -> Int32 {
        let st = lockSync { handles.removeValue(forKey: handle) }
        guard let state = st else { return 0 }
        if state.isWritable && !state.hadError {
            let drainRc = drainWriteBuffer(handle: handle)
            if drainRc != 0 {
                // Abort commit if buffered data could not be written
                _ = runSync(timeout: 30) { _ = try await self.pool.release(handleId: handle, commit: false); return 0 }
                return drainRc
            }
        }
        // Writable handles commit only if no write/flush error occurred; otherwise staging is aborted on phone.
        let doCommit = state.isWritable ? (commit && !state.hadError) : false

        let res: Result<EntryInfo?, SatError> = runSync(timeout: 150) {
            try await self.pool.release(handleId: handle, commit: doCommit)
        }
        switch res {
        case .success(let info):
            if let info = info, doCommit && state.isWritable {
                cachePutAttr(info, forPath: state.path)
            }
            invalidateParentOf(state.path)
            return 0
        case .failure(let e):
            return -e.posixErrno
        }
    }

    private func handleUnlink(path: String) -> Int32 {
        switch runSync(timeout: 40, { try await self.pool.unlink(path) }) {
        case .success:
            invalidateParentOf(path)
            lockSync { attrCache.removeValue(forKey: path) }
            return 0
        case .failure(let e):
            invalidateParentOf(path)
            lockSync { attrCache.removeValue(forKey: path) }
            return -e.posixErrno
        }
    }

    private func handleMkdir(path: String) -> Int32 {
        switch runSync(timeout: 40, { try await self.pool.mkdir(path, conflictPolicy: .fail) }) {
        case .success(let (info, _)):
            cachePutAttr(info, forPath: path)
            invalidateParentOf(path)
            return 0
        case .failure(let e):
            return -e.posixErrno
        }
    }

    private func handleRmdir(path: String) -> Int32 {
        switch runSync(timeout: 40, { try await self.pool.rmdir(path) }) {
        case .success:
            invalidateParentOf(path)
            invalidateCachesUnder(path)
            return 0
        case .failure(let e):
            return -e.posixErrno
        }
    }

    private func handleRename(oldPath: String, newPath: String, flags: UInt32) -> Int32 {
        // Darwin rename flags: RENAME_SECLUDE? Only pass OVERWRITE(1) or NOREPLACE(2) to server.
        // macOS libfuse passes flags: 0 = plain rename, RENAME_SWAP = 2 (0x2), RENAME_EXCL = 4 (0x4).
        // Translate Darwin flags to SAT protocol flags:
        var satFlags: UInt32 = RenameFlag.overwrite
        // Darwin RENAME_EXCL is 0x00000004 — mapped by C bridge raw flags: 0x4 means EXCL on Darwin!
        if (flags & 0x4) != 0 { satFlags = RenameFlag.noReplace }
        // Darwin RENAME_SWAP (0x2) is atomic swap: return ENOTSUP cleanly so caller knows swap not supported.
        if (flags & 0x2) != 0 { return -ENOTSUP }

        switch runSync(timeout: 240, { try await self.pool.rename(oldPath, newPath, flags: satFlags) }) {
        case .success(let info):
            cachePutAttr(info, forPath: newPath)
            lockSync { attrCache.removeValue(forKey: oldPath) }
            invalidateParentOf(oldPath)
            invalidateParentOf(newPath)
            lockSync {
                // Move inode mappings so inode numbers stay stable across renames
                var moves: [(UInt64, String, String)] = []
                for (ino, p) in inoToPath {
                    if p == oldPath {
                        moves.append((ino, p, newPath))
                    } else if p.hasPrefix(oldPath + "/") {
                        moves.append((ino, p, newPath + String(p.dropFirst(oldPath.count))))
                    }
                }
                for (i, oldP, newP) in moves {
                    pathToIno.removeValue(forKey: oldP)
                    pathToIno[newP] = i
                    inoToPath[i] = newP
                }
            }
            return 0
        case .failure(let e):
            logOpErr("RENAME \(oldPath) -> \(newPath)", path: oldPath, code: e.code, msg: e.messageText)
            return -e.posixErrno
        }
    }

    private func handleSetattr(path: String, mask: UInt32, size: UInt64, mtimeMs: Int64,
                               mode: UInt32, handle: UInt64, out: UnsafeMutablePointer<SatAttr>) -> Int32 {
        // Check open writable handle first for SIZE truncation
        let handleToUse: UInt64 = {
            if handle != 0 { return handle }
            if let found = lockSync({ handles.first(where: { $0.value.isWritable && $0.value.path == path })?.key }) {
                return found
            }
            return 0
        }()

        switch runSync(timeout: 40, { try await self.pool.setattr(path: path, mask: mask, size: size, mtimeMs: mtimeMs, mode: mode, handleId: handleToUse) }) {
        case .success(let info):
            var finalInfo = info
            if (mask & SetAttrMask.size) != 0 {
                finalInfo.size = size
                for key in lockSync({ Array(handles.keys) }) {
                    lockSync {
                        if var st = handles[key], st.path == path {
                            st.knownSize = size
                            handles[key] = st
                        }
                    }
                }
            }
            cachePutAttr(finalInfo, forPath: path)
            if (mask & SetAttrMask.size) != 0 { invalidateParentOf(path) }
            out.pointee = PathUtil.attrFor(finalInfo, ino: ino(for: path))
            return 0
        case .failure(let e):
            return -e.posixErrno
        }
    }

    private var cachedStatfs: (total: UInt64, avail: UInt64, bsize: UInt32, atMs: Int64)?

    private func handleStatfs(total: UnsafeMutablePointer<UInt64>, avail: UnsafeMutablePointer<UInt64>,
                              bsize: UnsafeMutablePointer<UInt32>, nmax: UnsafeMutablePointer<UInt32>) -> Int32 {
        let now = nowMs()
        if let c = lockSync({ cachedStatfs }), now - c.atMs < 15_000 {
            total.pointee = c.total
            avail.pointee = c.avail
            bsize.pointee = c.bsize
            nmax.pointee = 255
            return 0
        }
        switch runSync(timeout: 15, { try await self.pool.statfs() }) {
        case .success(let s):
            lockSync { cachedStatfs = (s.totalBytes, s.availBytes, s.blockSize, nowMs()) }
            total.pointee = s.totalBytes
            avail.pointee = s.availBytes
            bsize.pointee = s.blockSize
            nmax.pointee = 255
            return 0
        case .failure(let e):
            return -e.posixErrno
        }
    }

    private func handleAccess(path: String, mode: Int32) -> Int32 {
        if path == "/" { return 0 }
        // (mount-time path log removed; miss log below)
        // Fast path: FSKit issues multiple ACCESS checks (incl. W_OK/security actions) per lstat on a noowners volume.
        // Serve from any cached EntryInfo for known-listed paths — file data open/read/write/unlink still hit the phone
        // authoritatively, and handleGetattr NOENT self-healing evicts deleted entries. Only unknown paths check phone.
        let known = lockSync { attrCache[path] != nil }
        if known { bumpDiag("access_hit"); return 0 }
        bumpDiag("access_miss_rpc")
        // Fetch EntryInfo (existence check) and cache it so repeated FSKit ACCESS checks on the same
        // parent directory or file do not each pay a Wi-Fi round trip.
        switch runSync(timeout: 15, { try await self.pool.stat(path) }) {
        case .success(let info):
            cachePutAttr(info, forPath: path)
            return 0
        case .failure(let e):
            if (mode & 2) != 0, e.code == StatusCode.notsup {
                return 0 // treat unsupported W_OK as OK when storage is mounted RW
            }
            return -e.posixErrno
        }
    }

    private func handleMounted() -> Int32 {
        onMountedCallback?()
        let poolRef = self.pool
        Task.detached(priority: .background) {
            // Create .metadata_never_index so Spotlight never indexes the wireless volume
            if let (h, _, _) = try? await poolRef.open(path: "/.metadata_never_index", darwinFlags: Int32(O_WRONLY | O_CREAT | O_EXCL), conflictPolicy: .fail) {
                _ = try? await poolRef.release(handleId: h, commit: true)
            }
            // Create .Trashes so Finder Trash works cleanly on local volumes
            _ = try? await poolRef.mkdir("/.Trashes", conflictPolicy: .fail)
        }
        return 0
    }

    private func handleLoopEnded() {
        let handlesSnapshot = lockSync { Array(handles.keys) }
        lockSync { handles.removeAll(); writeBuffers.removeAll() }
        out.send(["type": "unmounting", "openHandles": handlesSnapshot.count])
        pool.closeAll()
    }

    // MARK: - Activity / throughput reporting

    private func recordActivity(path: String, direction: String, deltaBytes: Int64, totalSize: Int64) {
        lockSync {
            let now = nowMs()
            windowEvents.append((now, deltaBytes))
            while let first = windowEvents.first, now - first.ms > 3_000 {
                windowEvents.removeFirst()
            }
            let key = "\(direction):\(path)"
            let prev = activeIo[key]
            let done = (prev?.done ?? 0) + deltaBytes
            activeIo[key] = (path: path, direction: direction, done: done, total: max(totalSize, done), lastMs: now)
        }
    }

    func currentStatsSnapshot() -> [String: Any] {
        lockSync {
            let now = nowMs()
            while let first = windowEvents.first, now - first.ms > 3_000 {
                windowEvents.removeFirst()
            }
            activeIo = activeIo.filter { now - $0.value.lastMs < 6_000 }
            let bytesWindow = windowEvents.reduce(Int64(0)) { $0 + $1.bytes }
            let bps = Double(bytesWindow) / 3.0
            let activeList = activeIo.values.map { item -> [String: Any] in
                [
                    "path": item.path,
                    "direction": item.direction,
                    "doneBytes": item.done,
                    "totalBytes": item.total
                ]
            }
            if ProcessInfo.processInfo.environment["SATFS_DEBUG_STATS"] != nil, now - lastDiagMs >= 1000 {
                let delta = diagCounts.filter { (k, v) in v != (lastDiagCounts[k] ?? 0) }
                if !delta.isEmpty {
                    let line = "[satfs-diag] " + delta.keys.sorted().map { "\($0)=\(delta[$0]!)" }.joined(separator: " ") + "\n"
                    FileHandle.standardError.write(Data(line.utf8))
                    lastDiagCounts = diagCounts
                    lastDiagMs = now
                }
            }
            return [
                "type": "stats",
                "bytesPerSec": bps,
                "activeTransfers": activeList,
                "activeCount": activeList.count
            ]
        }
    }

    /// Called by main.swift on shutdown to release any lingering handles cleanly.
    func releaseAllOpenHandlesBestEffort() {
        let keys = lockSync { Array(handles.keys) }
        for h in keys {
            _ = handleRelease(handle: h, commit: true)
        }
    }
}

private final class ResultBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Result<T, SatError>?

    func store(_ result: Result<T, SatError>) {
        lock.lock()
        value = result
        lock.unlock()
    }

    func load() -> Result<T, SatError>? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
