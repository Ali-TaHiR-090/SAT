package app.sat.android.storage

import android.content.Context
import android.os.Environment
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import app.sat.android.protocol.ConflictPolicy
import app.sat.android.protocol.DEFAULT_DIR_MODE
import app.sat.android.protocol.DEFAULT_FILE_MODE
import app.sat.android.protocol.EntryInfo
import app.sat.android.protocol.EntryKind
import app.sat.android.protocol.OpenFlag
import app.sat.android.protocol.RenameFlag
import app.sat.android.protocol.SatException
import app.sat.android.protocol.SetAttrMask
import app.sat.android.protocol.Status
import app.sat.android.security.CryptoBox
import org.json.JSONObject
import java.io.File
import java.io.FileDescriptor
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicLong

/**
 * Direct POSIX storage backend used when Android's official "All files access" permission
 * (MANAGE_EXTERNAL_STORAGE, granted explicitly by user in system Settings) is active.
 *
 * Jailed strictly to /storage/emulated/0 with canonical-path and symlink-escape checks.
 * Writes use sibling staging files and atomic rename(2) commits, never in-place overwrites.
 */
class PosixStorageBackend(private val appContext: Context) : StorageBackend {

    private val rootDir: File by lazy { Environment.getExternalStorageDirectory().canonicalFile }
    private val handleCounter = AtomicLong(1000)
    private val handles = ConcurrentHashMap<Long, PosixHandle>()
    private val xferHandles = ConcurrentHashMap<String, PosixXferHandle>()
    private val disconnectedSessions = ConcurrentHashMap.newKeySet<String>()
    private val janitorStarted = java.util.concurrent.atomic.AtomicBoolean(false)

    private class PosixHandle(
        val id: Long,
        val fd: FileDescriptor,
        val writable: Boolean,
        @Volatile var logicalSize: Long,
        @Volatile var targetPath: String,
        val stagingPath: String?,
        val parentPath: String,
        val ownerSession: String,
        @Volatile var lastTouchedMs: Long = System.currentTimeMillis(),
        @Volatile var closed: Boolean = false
    ) {
        val lock = Any()
    }

    private class PosixXferHandle(
        val token: String,
        val partFile: File,
        val metaFile: File,
        val destPath: String,
        val totalSize: Long,
        val sha256Hex: String,
        val policy: Int,
        val fd: FileDescriptor,
        @Volatile var currentOffset: Long,
        @Volatile var lastFlushedOffset: Long = currentOffset,
        @Volatile var lastUsedMs: Long = System.currentTimeMillis(),
        @Volatile var closed: Boolean = false
    ) {
        val lock = Any()
    }

    private val activeTransfers = ConcurrentHashMap<String, SafStorage.ActiveTransfer>()
    private val window = java.util.ArrayDeque<LongArray>()

    private fun recordDelta(key: String, path: String, dir: String, total: Long, bytes: Long) {
        val now = System.currentTimeMillis()
        val prev = activeTransfers[key]
        activeTransfers[key] = SafStorage.ActiveTransfer(
            id = key, path = path, direction = dir,
            totalBytes = total, transferredBytes = (prev?.transferredBytes ?: 0L) + bytes,
            startedAtMs = prev?.startedAtMs ?: now, lastUpdateMs = now
        )
        synchronized(window) {
            window.addLast(longArrayOf(now, bytes))
            while (window.isNotEmpty() && now - window.first()[0] > 3_000L) window.removeFirst()
        }
    }

    override fun finishTransfer(handleKey: String) {
        activeTransfers.remove(handleKey)
    }

    override fun getTransferSnapshot(): Triple<List<SafStorage.ActiveTransfer>, Double, Int> {
        val now = System.currentTimeMillis()
        activeTransfers.entries.removeIf { now - it.value.lastUpdateMs > 10_000L }
        val rate = synchronized(window) {
            while (window.isNotEmpty() && now - window.first()[0] > 3_000L) window.removeFirst()
            window.sumOf { it[1] } / 3.0
        }
        return Triple(activeTransfers.values.sortedBy { it.startedAtMs }, rate, handles.size)
    }

    override fun hasStorageAccess(): Boolean = Environment.isExternalStorageManager()

    override fun describeMode(): String = "Full Shared Storage (All files access)"

    private fun requireAccess() {
        if (!hasStorageAccess()) throw SatException(Status.ACCES, "All files access is not enabled on the phone")
    }

    /** Resolves a wire path safely inside rootDir, rejecting symlink escapes outside shared storage. */
    private fun resolveFile(wirePath: String, mustExist: Boolean = true): File {
        requireAccess()
        val segs = PathSanitizer.clientSegments(wirePath)
        val rel = segs.joinToString("/")
        val raw = if (rel.isEmpty()) rootDir else File(rootDir, rel)
        return try {
            if (mustExist) {
                val canon = raw.canonicalFile
                if (canon.path != rootDir.path && !canon.path.startsWith(rootDir.path + "/")) {
                    throw SatException(Status.ACCES, "Path escapes shared storage root")
                }
                if (!canon.exists()) throw SatException(Status.NOENT, "No such file or directory: $wirePath")
                canon
            } else {
                // Target may not exist yet; its parent MUST exist and be inside root
                val parent = raw.parentFile ?: throw SatException(Status.INVAL, "Invalid path")
                val parentCanon = parent.canonicalFile
                if (parentCanon.path != rootDir.path && !parentCanon.path.startsWith(rootDir.path + "/")) {
                    throw SatException(Status.ACCES, "Parent path escapes shared storage root")
                }
                val leaf = raw.name
                PathSanitizer.validateNewLeafName(leaf)
                File(parentCanon, leaf)
            }
        } catch (e: SatException) {
            throw e
        } catch (e: Exception) {
            throw SatException(Status.NOENT, "Cannot resolve path: ${e.message}")
        }
    }

    private fun statToInfo(file: File, nameOverride: String? = null): EntryInfo {
        return try {
            val st = Os.stat(file.path)
            val isDir = (st.st_mode and OsConstants.S_IFMT) == OsConstants.S_IFDIR
            val name = nameOverride ?: (if (file.path == rootDir.path) "" else file.name)
            EntryInfo(
                name = name,
                kind = if (isDir) EntryKind.DIR else EntryKind.FILE,
                size = if (isDir) 0L else st.st_size,
                mtimeMs = st.st_mtime * 1000L,
                mode = if (isDir) DEFAULT_DIR_MODE else DEFAULT_FILE_MODE
            )
        } catch (e: ErrnoException) {
            throw SatException(mapErrno(e.errno), "stat failed: ${e.message}")
        }
    }

    override fun statfs(): LongArray {
        return try {
            val stat = android.os.StatFs(rootDir.path)
            longArrayOf(stat.blockCountLong * stat.blockSizeLong, stat.availableBlocksLong * stat.blockSizeLong, 4096L)
        } catch (_: Exception) {
            longArrayOf(0L, 0L, 4096L)
        }
    }

    override fun stat(path: String, clientView: Boolean): EntryInfo {
        val f = resolveFile(path, mustExist = true)
        val isRoot = f.path == rootDir.path
        return statToInfo(f, if (isRoot) "" else f.name)
    }

    override fun readdir(path: String, offsetIndex: Int, maxCount: Int): Triple<List<EntryInfo>, Boolean, Int> {
        val f = resolveFile(path, mustExist = true)
        if (!f.isDirectory) throw SatException(Status.NOTDIR, "Not a directory: $path")
        val all = (f.listFiles() ?: emptyArray())
            .filter { !PathSanitizer.isInternalName(it.name) }
            .sortedWith { a, b ->
                val c = a.name.compareTo(b.name, ignoreCase = true)
                if (c != 0) c else a.name.compareTo(b.name)
            }
        val start = offsetIndex.coerceIn(0, all.size)
        val limit = if (maxCount <= 0) 4096 else minOf(maxCount, 16384)
        val end = minOf(all.size, start + limit)
        val list = ArrayList<EntryInfo>(end - start)
        for (i in start until end) list.add(statToInfo(all[i]))
        return Triple(list, end < all.size, end)
    }

    override fun open(path: String, openMode: Int, conflictPolicy: Int, sessionId: String): Pair<Long, Pair<EntryInfo, String>> {
        val canonicalPath = PathSanitizer.canonical(path)
        val segs = PathSanitizer.segments(canonicalPath)
        if (segs.isEmpty()) throw SatException(Status.ISDIR, "Cannot open storage root as a file")

        val writable = (openMode and OpenFlag.WRITE) != 0
        if (!writable) {
            val f = resolveFile(canonicalPath, true)
            if (f.isDirectory) throw SatException(Status.ISDIR, "Is a directory: $path")
            val fd = try { Os.open(f.path, OsConstants.O_RDONLY, 0) } catch (e: ErrnoException) {
                throw SatException(mapErrno(e.errno), "Open failed: ${e.message}")
            }
            val size = try { Os.fstat(fd).st_size } catch (_: Exception) { f.length() }
            val id = handleCounter.getAndIncrement()
            handles[id] = PosixHandle(id, fd, false, size, canonicalPath, null, canonicalPath, sessionId)
            return Pair(id, Pair(statToInfo(f, f.name), canonicalPath))
        }

        val truncate = (openMode and OpenFlag.TRUNCATE) != 0
        val create = (openMode and OpenFlag.CREATE) != 0
        val exclusive = (openMode and OpenFlag.EXCLUSIVE) != 0
        val append = (openMode and OpenFlag.APPEND) != 0

        val parentDir = resolveFile(if (segs.size == 1) "/" else "/" + segs.dropLast(1).joinToString("/"), mustExist = true)
        if (!parentDir.isDirectory) throw SatException(Status.NOTDIR, "Parent is not a directory")

        var targetName = segs.last()
        var targetFile = File(parentDir, targetName)

        if (targetFile.exists()) {
            if (create && exclusive) throw SatException(Status.EXIST, "File already exists: $path")
            if (targetFile.isDirectory) throw SatException(Status.ISDIR, "Is a directory: $path")
            if (conflictPolicy == ConflictPolicy.SKIP && !truncate) throw SatException(Status.CONFLICT, "File exists (Skip policy)")
            if (conflictPolicy == ConflictPolicy.KEEP_BOTH) {
                targetName = PathSanitizer.uniqueName(targetName) { File(parentDir, it).exists() }
                targetFile = File(parentDir, targetName)
            }
        } else if (!create) {
            throw SatException(Status.NOENT, "No such file or directory: $path")
        }

        val targetCanonicalPath = if (segs.size == 1) "/$targetName" else "/" + segs.dropLast(1).joinToString("/") + "/$targetName"
        val targetExistedBefore = targetFile.exists()

        if (!targetExistedBefore) {
            // New file: create real target immediately so POSIX namespace visibility holds (open/stat/rename see it at once).
            val fd = try {
                Os.open(targetFile.path, OsConstants.O_RDWR or OsConstants.O_CREAT or OsConstants.O_EXCL, 0x1A4)
            } catch (e: ErrnoException) {
                throw SatException(mapErrno(e.errno), "Could not create new file: ${e.message}")
            }
            val id = handleCounter.getAndIncrement()
            handles[id] = PosixHandle(id, fd, true, 0L, targetCanonicalPath, null, parentDir.absolutePath, sessionId)
            val info = EntryInfo(targetName, EntryKind.FILE, 0L, System.currentTimeMillis(), DEFAULT_FILE_MODE)
            return Pair(id, Pair(info, targetCanonicalPath))
        }

        // Existing file overwrite: stage into sibling file so original is untouched until atomic rename commit
        val stagingFile = File(parentDir, ".sat-write-${UUID.randomUUID().toString().replace("-", "")}")

        var initialSize = 0L
        try {
            val sfd = Os.open(stagingFile.path, OsConstants.O_RDWR or OsConstants.O_CREAT or OsConstants.O_EXCL, 0x1A4)
            try {
                if (targetFile.exists() && !truncate) {
                    // Local copy of existing file into stage so partial/random edits preserve other regions
                    val srcFd = Os.open(targetFile.path, OsConstants.O_RDONLY, 0)
                    try {
                        val buf = ByteArray(256 * 1024)
                        var off = 0L
                        while (true) {
                            val n = Os.pread(srcFd, buf, 0, buf.size, off)
                            if (n <= 0) break
                            var wo = 0
                            while (wo < n) wo += Os.pwrite(sfd, buf, wo, n - wo, off + wo)
                            off += n
                        }
                        initialSize = off
                    } finally {
                        Os.close(srcFd)
                    }
                }
                Os.ftruncate(sfd, initialSize)
                val id = handleCounter.getAndIncrement()
                val actualTarget = targetCanonicalPath
                handles[id] = PosixHandle(id, sfd, true, initialSize, actualTarget, stagingFile.absolutePath, parentDir.absolutePath, sessionId)
                val info = EntryInfo(targetName, EntryKind.FILE, initialSize, System.currentTimeMillis(), DEFAULT_FILE_MODE)
                return Pair(id, Pair(info, actualTarget))
            } catch (e: Exception) {
                runCatching { Os.close(sfd) }
                throw e
            }
        } catch (e: ErrnoException) {
            runCatching { stagingFile.delete() }
            throw SatException(mapErrno(e.errno), "Failed creating staging file: ${e.message}")
        } catch (e: Exception) {
            runCatching { stagingFile.delete() }
            throw SatException(Status.IO, "Staging failed: ${e.message}")
        }
    }

    override fun read(handleId: Long, offset: Long, length: Int): ByteArray {
        if (length < 0 || length > 4 * 1024 * 1024) throw SatException(Status.INVAL, "Invalid read length")
        val h = handles[handleId] ?: throw SatException(Status.NOENT, "Unknown handle $handleId")
        synchronized(h.lock) {
            if (h.closed) throw SatException(Status.NOENT, "Handle closed")
            h.lastTouchedMs = System.currentTimeMillis()
            if (offset >= h.logicalSize) return ByteArray(0)
            val want = minOf(length.toLong(), h.logicalSize - offset).toInt()
            val buf = ByteArray(want)
            var total = 0
            try {
                while (total < want) {
                    val n = Os.pread(h.fd, buf, total, want - total, offset + total)
                    if (n <= 0) break
                    total += n
                }
            } catch (e: ErrnoException) {
                throw SatException(mapErrno(e.errno), "pread failed: ${e.message}")
            }
            if (total > 0) recordDelta("h$handleId", h.targetPath, "download", h.logicalSize, total.toLong())
            return if (total == want) buf else buf.copyOf(total)
        }
    }

    override fun write(handleId: Long, offset: Long, data: ByteArray): Long {
        val h = handles[handleId] ?: throw SatException(Status.NOENT, "Unknown handle $handleId")
        synchronized(h.lock) {
            if (h.closed || !h.writable) throw SatException(Status.ACCES, "Handle not writable")
            h.lastTouchedMs = System.currentTimeMillis()
            var wo = 0
            try {
                while (wo < data.size) {
                    wo += Os.pwrite(h.fd, data, wo, data.size - wo, offset + wo)
                }
            } catch (e: ErrnoException) {
                throw SatException(mapErrno(e.errno), "pwrite failed: ${e.message}")
            }
            h.logicalSize = maxOf(h.logicalSize, offset + data.size)
            recordDelta("h$handleId", h.targetPath, "upload", h.logicalSize, data.size.toLong())
            return data.size.toLong()
        }
    }

    override fun flush(handleId: Long): EntryInfo {
        val h = handles[handleId] ?: throw SatException(Status.NOENT, "Unknown handle $handleId")
        synchronized(h.lock) {
            if (h.closed) throw SatException(Status.NOENT, "Handle closed")
            h.lastTouchedMs = System.currentTimeMillis()
            if (h.writable) {
                try {
                    Os.ftruncate(h.fd, h.logicalSize)
                    Os.fsync(h.fd)
                } catch (e: ErrnoException) {
                    throw SatException(mapErrno(e.errno), "Flush/fsync failed: ${e.message}")
                }
                return EntryInfo(PathSanitizer.basename(h.targetPath), EntryKind.FILE, h.logicalSize, System.currentTimeMillis(), DEFAULT_FILE_MODE)
            }
            return EntryInfo(h.targetPath.substringAfterLast('/'), EntryKind.FILE, h.logicalSize, 0L, DEFAULT_FILE_MODE)
        }
    }

    override fun release(handleId: Long, commit: Boolean): Pair<EntryInfo, String> {
        val h = handles.remove(handleId) ?: throw SatException(Status.NOENT, "Unknown handle $handleId")
        finishTransfer("h$handleId")
        synchronized(h.lock) {
            if (h.closed) return Pair(statToInfo(resolveFile(h.targetPath, false), PathSanitizer.basename(h.targetPath)), h.targetPath)
            h.closed = true
            if (!h.writable) {
                runCatching { Os.close(h.fd) }
                return try {
                    Pair(stat(h.targetPath), h.targetPath)
                } catch (_: Exception) {
                    Pair(EntryInfo(PathSanitizer.basename(h.targetPath), EntryKind.FILE, h.logicalSize, 0, DEFAULT_FILE_MODE), h.targetPath)
                }
            }
            if (h.stagingPath == null) {
                // Direct new-file handle: file already exists in namespace at targetPath
                if (commit) {
                    try {
                        Os.ftruncate(h.fd, h.logicalSize)
                        Os.fsync(h.fd)
                    } catch (_: Exception) { }
                    runCatching { Os.close(h.fd) }
                    val info = try { stat(h.targetPath) } catch (_: Exception) { EntryInfo(PathSanitizer.basename(h.targetPath), EntryKind.FILE, h.logicalSize, System.currentTimeMillis(), DEFAULT_FILE_MODE) }
                    return Pair(info, h.targetPath)
                } else {
                    runCatching { Os.close(h.fd) }
                    // Only remove file we ourselves created in this open if path still points to our new file
                    runCatching { val f = resolveFile(h.targetPath, false); if (f.exists() && f.isFile) f.delete() }
                    val orig = try { stat(h.targetPath) } catch (_: Exception) { EntryInfo(PathSanitizer.basename(h.targetPath), EntryKind.FILE, 0, System.currentTimeMillis(), DEFAULT_FILE_MODE) }
                    return Pair(orig, h.targetPath)
                }
            }

            if (!commit) {
                runCatching { Os.close(h.fd) }
                h.stagingPath?.let { runCatching { File(it).delete() } }
                val orig = try { stat(h.targetPath) } catch (_: Exception) { EntryInfo(PathSanitizer.basename(h.targetPath), EntryKind.FILE, 0, 0, DEFAULT_FILE_MODE) }
                return Pair(orig, h.targetPath)
            }

            // Commit via atomic rename(2) on same filesystem
            try {
                Os.ftruncate(h.fd, h.logicalSize)
                Os.fsync(h.fd)
            } catch (e: ErrnoException) {
                runCatching { Os.close(h.fd) }
                h.stagingPath?.let { runCatching { File(it).delete() } }
                throw SatException(mapErrno(e.errno), "Commit flush failed: ${e.message}")
            }
            runCatching { Os.close(h.fd) }

            val staging = File(h.stagingPath!!)
            val targetFile = resolveFile(h.targetPath, mustExist = false)
            if (targetFile.isDirectory) {
                staging.delete()
                throw SatException(Status.ISDIR, "Cannot overwrite directory with file")
            }
            try {
                Os.rename(staging.path, targetFile.path)
            } catch (e: ErrnoException) {
                runCatching { staging.delete() }
                throw SatException(mapErrno(e.errno), "Atomic rename failed: ${e.message}")
            }
            val info = statToInfo(targetFile, targetFile.name)
            return Pair(info, h.targetPath)
        }
    }

    override fun mkdir(path: String, conflictPolicy: Int): Pair<EntryInfo, String> {
        val canonicalPath = PathSanitizer.canonical(path)
        val segs = PathSanitizer.segments(canonicalPath)
        if (segs.isEmpty()) throw SatException(Status.EXIST, "Storage root already exists")
        resolveFile(if (segs.size == 1) "/" else "/" + segs.dropLast(1).joinToString("/"), mustExist = true)

        var leaf = segs.last()
        var target = resolveFile(canonicalPath, mustExist = false)
        if (target.exists()) {
            if (conflictPolicy == ConflictPolicy.KEEP_BOTH) {
                leaf = PathSanitizer.uniqueName(leaf) { File(target.parentFile, it).exists() }
                target = File(target.parentFile, leaf)
            } else if (conflictPolicy == ConflictPolicy.FAIL) {
                throw SatException(Status.EXIST, "Already exists: $path")
            } else if (target.isDirectory) {
                return Pair(statToInfo(target), canonicalPath)
            } else {
                throw SatException(Status.EXIST, "File with same name exists")
            }
        }
        try {
            Os.mkdir(target.path, 0x1ED)
        } catch (e: ErrnoException) {
            throw SatException(mapErrno(e.errno), "mkdir failed: ${e.message}")
        }
        return Pair(statToInfo(target, leaf), PathSanitizer.join(if (segs.size == 1) "/" else "/" + segs.dropLast(1).joinToString("/"), leaf))
    }

    override fun unlink(path: String) {
        val f = resolveFile(path, true)
        if (f.path == rootDir.path) throw SatException(Status.BUSY, "Cannot unlink storage root")
        if (f.isDirectory) throw SatException(Status.ISDIR, "Is a directory")
        try {
            java.nio.file.Files.delete(f.toPath())
        } catch (e: Exception) {
            throw SatException(mapFileException(e), "unlink failed: ${e.message}")
        }
    }

    override fun rmdir(path: String) {
        val f = resolveFile(path, true)
        if (f.path == rootDir.path) throw SatException(Status.BUSY, "Cannot remove storage root")
        if (!f.isDirectory) throw SatException(Status.NOTDIR, "Not a directory")
        try {
            java.nio.file.Files.delete(f.toPath())
        } catch (e: Exception) {
            throw SatException(mapFileException(e), "rmdir failed: ${e.message}")
        }
    }

    override fun rename(oldPath: String, newPath: String, flags: Int): Pair<EntryInfo, String> {
        if ((flags and RenameFlag.SWAP) != 0) throw SatException(Status.NOTSUP, "RENAME_SWAP not supported")
        val oldC = PathSanitizer.canonical(oldPath)
        val newC = PathSanitizer.canonical(newPath)
        val oldF = resolveFile(oldC, true)
        if (oldF.path == rootDir.path) throw SatException(Status.BUSY, "Cannot rename storage root")
        if (oldC == newC) return Pair(statToInfo(oldF), newC)
        if (newC.startsWith("$oldC/")) throw SatException(Status.INVAL, "Cannot move directory into itself")

        val newF = resolveFile(newC, mustExist = false)
        if (!newF.parentFile.exists() || !newF.parentFile.isDirectory) throw SatException(Status.NOENT, "Destination parent directory does not exist")

        if (newF.exists()) {
            if ((flags and RenameFlag.NOREPLACE) != 0 || (flags and RenameFlag.OVERWRITE) == 0) {
                throw SatException(Status.EXIST, "Destination already exists: $newC")
            }
            if (!oldF.isDirectory && newF.isDirectory) throw SatException(Status.ISDIR, "Cannot overwrite directory with file")
            if (oldF.isDirectory && !newF.isDirectory) throw SatException(Status.NOTDIR, "Cannot overwrite file with directory")
        }
        try {
            Os.rename(oldF.path, newF.path)
        } catch (e: ErrnoException) {
            throw SatException(mapErrno(e.errno), "rename failed: ${e.message}")
        }

        // Update open staged handles pointing at moved paths so commits land at new location
        for (h in handles.values) {
            synchronized(h.lock) {
                if (h.targetPath == oldC) {
                    h.targetPath = newC
                } else if (h.targetPath.startsWith("$oldC/")) {
                    h.targetPath = newC + h.targetPath.removePrefix(oldC)
                }
            }
        }
        return Pair(statToInfo(newF, newF.name), newC)
    }

    override fun setattr(path: String, mask: Int, size: Long, mtimeMs: Long, mode: Int, handleId: Long): EntryInfo {
        // If operating on an open file handle, operate on its open fd (staging or direct) and return handle metadata.
        // A newly created file's final path does NOT exist until commit — resolving target path would wrongly fail ENOENT.
        val h = if (handleId != 0L) handles[handleId] else null
        if (h != null) {
            synchronized(h.lock) {
                if (h.closed) throw SatException(Status.NOENT, "File handle is closed")
                if ((mask and SetAttrMask.SIZE) != 0) {
                    if (!h.writable) throw SatException(Status.INVAL, "Cannot truncate read-only file handle")
                    if (size < 0) throw SatException(Status.INVAL, "Negative truncate size")
                    try {
                        Os.ftruncate(h.fd, size)
                        h.logicalSize = size
                    } catch (e: ErrnoException) {
                        throw SatException(mapErrno(e.errno), "ftruncate on handle failed: ${e.message}")
                    }
                }
                if ((mask and SetAttrMask.MTIME) != 0 && mtimeMs > 0 && h.stagingPath != null) {
                    runCatching { File(h.stagingPath).setLastModified(mtimeMs) }
                }
                return EntryInfo(PathSanitizer.basename(h.targetPath), EntryKind.FILE, h.logicalSize, System.currentTimeMillis(), DEFAULT_FILE_MODE)
            }
        }

        val f = resolveFile(path, true)
        if ((mask and SetAttrMask.SIZE) != 0) {
            if (f.isDirectory) throw SatException(Status.ISDIR, "Cannot truncate directory")
            try {
                val fd = Os.open(f.path, OsConstants.O_RDWR, 0)
                try {
                    Os.ftruncate(fd, size)
                    Os.fsync(fd)
                } finally { Os.close(fd) }
            } catch (e: ErrnoException) {
                throw SatException(mapErrno(e.errno), "truncate failed: ${e.message}")
            }
        }
        if ((mask and SetAttrMask.MTIME) != 0 && mtimeMs > 0) {
            runCatching { File(f.path).setLastModified(mtimeMs) }
        }
        return stat(path)
    }

    override fun access(path: String, mode: Int) {
        val f = resolveFile(path, mustExist = (mode != 0))
        if (mode == 0 && !f.exists()) throw SatException(Status.NOENT, "Not found")
    }

    override fun sha256(path: String): Pair<Long, ByteArray> {
        val f = resolveFile(path, true)
        if (f.isDirectory) throw SatException(Status.ISDIR, "Cannot hash directory")
        val digest = java.security.MessageDigest.getInstance("SHA-256")
        var total = 0L
        try {
            val fd = Os.open(f.path, OsConstants.O_RDONLY, 0)
            try {
                val buf = ByteArray(1024 * 1024)
                var off = 0L
                while (true) {
                    val n = Os.pread(fd, buf, 0, buf.size, off)
                    if (n <= 0) break
                    digest.update(buf, 0, n)
                    off += n
                    total += n
                }
            } finally { Os.close(fd) }
        } catch (e: ErrnoException) {
            throw SatException(mapErrno(e.errno), "Hash read failed: ${e.message}")
        }
        return Pair(total, digest.digest())
    }

    // -------------------------------------------------------------------------
    // Resumable transfers (XFER_*)
    // -------------------------------------------------------------------------

    private fun xferMetaDir(): File = File(appContext.filesDir, "posix_xfers").apply { mkdirs() }
    private fun metaFileFor(token: String) = File(xferMetaDir(), "$token.json")

    private fun saveMeta(h: PosixXferHandle) {
        val o = JSONObject()
            .put("token", h.token)
            .put("partPath", h.partFile.absolutePath)
            .put("destPath", h.destPath)
            .put("totalSize", h.totalSize)
            .put("sha256Hex", h.sha256Hex)
            .put("policy", h.policy)
        val f = metaFileFor(h.token)
        val tmp = File(f.parentFile, f.name + ".tmp")
        tmp.writeText(o.toString(), Charsets.UTF_8)
        tmp.renameTo(f)
    }

    override fun xferStart(destPath: String, totalSize: Long, expectedSha256Hex: String, policy: Int): Quartet<Long, String, String, Boolean> {
        val destC = PathSanitizer.canonical(destPath)
        val segs = PathSanitizer.segments(destC)
        if (segs.isEmpty()) throw SatException(Status.INVAL, "Destination cannot be root")
        val parentSegs = segs.dropLast(1)
        val parentDir = resolveFile(if (parentSegs.isEmpty()) "/" else "/" + parentSegs.joinToString("/"), true)
        val keyInput = CryptoBox.concat(destC.toByteArray(Charsets.UTF_8), "|".toByteArray(), totalSize.toString().toByteArray())
        val token = CryptoBox.sha256Hex(keyInput).take(24)

        val metaF = metaFileFor(token)
        if (metaF.exists()) {
            try {
                val o = JSONObject(metaF.readText(Charsets.UTF_8))
                if (o.getString("destPath") == destC && o.getLong("totalSize") == totalSize &&
                    o.optString("sha256Hex", "") == expectedSha256Hex) {
                    val partPath = o.getString("partPath")
                    val partFile = File(partPath)
                    if (partFile.exists() && partFile.parentFile.canonicalFile == parentDir.canonicalFile) {
                        val fd = Os.open(partFile.path, OsConstants.O_RDWR, 0)
                        try {
                            val sz = minOf(Os.fstat(fd).st_size, totalSize).coerceAtLeast(0L)
                            Os.ftruncate(fd, sz)
                            Os.close(fd)
                            return Quartet(sz, token, o.getString("actualDestPath") ?: destC, false)
                        } catch (e: Exception) {
                            runCatching { Os.close(fd) }
                        }
                    }
                }
            } catch (_: Exception) { }
        }

        val targetFile = File(parentDir, segs.last())
        if (targetFile.exists()) {
            if (policy == ConflictPolicy.SKIP) return Quartet(0L, token, destC, true)
        }
        var actualDest = destC
        if (targetFile.exists() && policy == ConflictPolicy.KEEP_BOTH) {
            val unique = PathSanitizer.uniqueName(segs.last()) { File(parentDir, it).exists() }
            actualDest = (if (parentSegs.isEmpty()) "" else "/" + parentSegs.joinToString("/")) + "/" + unique
        }

        val partFile = File(parentDir, ".sat-xfer-$token.part")
        if (partFile.exists()) runCatching { partFile.delete() }
        try {
            val fd = Os.open(partFile.path, OsConstants.O_RDWR or OsConstants.O_CREAT or OsConstants.O_EXCL, 0x1A4)
            Os.close(fd)
        } catch (e: ErrnoException) {
            throw SatException(mapErrno(e.errno), "Could not create partial transfer file: ${e.message}")
        }
        val h = PosixXferHandle(token, partFile, metaF, destC, totalSize, expectedSha256Hex, policy, FileDescriptor(), 0L)
        saveMetaWithActual(h, actualDest)
        return Quartet(0L, token, actualDest, false)
    }

    private fun saveMetaWithActual(h: PosixXferHandle, actualDest: String) {
        val o = JSONObject()
            .put("token", h.token)
            .put("partPath", h.partFile.absolutePath)
            .put("destPath", h.destPath)
            .put("actualDestPath", actualDest)
            .put("totalSize", h.totalSize)
            .put("sha256Hex", h.sha256Hex)
            .put("policy", h.policy)
        val f = metaFileFor(h.token)
        val tmp = File(f.parentFile, f.name + ".tmp")
        tmp.writeText(o.toString(), Charsets.UTF_8)
        tmp.renameTo(f)
    }

    private fun openXferHandle(token: String): PosixXferHandle {
        xferHandles[token]?.let { xh -> if (!xh.closed) { xh.lastUsedMs = System.currentTimeMillis(); return xh } }
        val metaF = metaFileFor(token)
        if (!metaF.exists()) throw SatException(Status.NOENT, "Unknown transfer token")
        val o = try { JSONObject(metaF.readText(Charsets.UTF_8)) } catch (_: Exception) { throw SatException(Status.NOENT, "Corrupt transfer sidecar") }
        val partFile = File(o.getString("partPath"))
        val partCanon = try { partFile.canonicalFile } catch (_: Exception) { throw SatException(Status.ACCES, "Invalid partial path") }
        if (!partCanon.path.startsWith(rootDir.path + "/")) throw SatException(Status.ACCES, "Partial path escapes root")
        val fd = try { Os.open(partCanon.path, OsConstants.O_RDWR, 0) } catch (e: ErrnoException) { throw SatException(mapErrno(e.errno), "Cannot open partial") }
        val sz = try { Os.fstat(fd).st_size } catch (_: Exception) { 0L }
        val xh = PosixXferHandle(
            token = token, partFile = partCanon, metaFile = metaF,
            destPath = o.getString("destPath"), totalSize = o.getLong("totalSize"),
            sha256Hex = o.optString("sha256Hex", ""), policy = o.optInt("policy", 1),
            fd = fd, currentOffset = sz
        )
        xferHandles[token] = xh
        return xh
    }

    override fun xferWrite(token: String, offset: Long, data: ByteArray): Long {
        val xh = openXferHandle(token)
        synchronized(xh.lock) {
            if (xh.closed) throw SatException(Status.DISCONNECTED, "Transfer handle closed")
            xh.lastUsedMs = System.currentTimeMillis()
            if (offset > xh.currentOffset) throw SatException(Status.INVAL, "Out-of-order chunk creates gap at offset $offset (expected <= ${xh.currentOffset})")
            var wo = 0
            try {
                while (wo < data.size) wo += Os.pwrite(xh.fd, data, wo, data.size - wo, offset + wo)
            } catch (e: ErrnoException) {
                throw SatException(mapErrno(e.errno), "Transfer write failed: ${e.message}")
            }
            xh.currentOffset = maxOf(xh.currentOffset, offset + data.size)
            recordDelta("x$token", xh.destPath, "upload", xh.totalSize, data.size.toLong())
            if (xh.currentOffset - xh.lastFlushedOffset >= 8L * 1024 * 1024) {
                runCatching { Os.fsync(xh.fd) }
                xh.lastFlushedOffset = xh.currentOffset
            }
            return xh.currentOffset
        }
    }

    override fun xferCommit(token: String): Pair<EntryInfo, String> {
        val xh = openXferHandle(token)
        synchronized(xh.lock) {
            runCatching { Os.fsync(xh.fd) }
            runCatching { Os.close(xh.fd) }
            xh.closed = true
            xferHandles.remove(token)
        }
        finishTransfer("x$token")

        val actualSize = xh.partFile.length()
        if (actualSize != xh.totalSize) {
            throw SatException(Status.IO, "Incomplete upload: partial is $actualSize bytes, expected ${xh.totalSize}")
        }
        if (xh.sha256Hex.isNotEmpty()) {
            val (_, actualSha) = sha256Absolute(xh.partFile)
            if (!CryptoBox.bytesToHex(actualSha).equals(xh.sha256Hex, ignoreCase = true)) {
                throw SatException(Status.IO, "SHA-256 verification failed — destination file untouched")
            }
        }

        val destRel = xh.destPath
        // Read actualDestPath from sidecar (may differ under KEEP_BOTH)
        var finalRel = destRel
        if (xh.metaFile.exists()) {
            try { finalRel = JSONObject(xh.metaFile.readText()).optString("actualDestPath", destRel).ifEmpty { destRel } } catch (_: Exception) { }
        }
        val targetF = resolveFile(finalRel, mustExist = false)
        if (targetF.isDirectory) throw SatException(Status.ISDIR, "Destination is a directory")
        try {
            Os.rename(xh.partFile.path, targetF.path)
        } catch (e: ErrnoException) {
            throw SatException(mapErrno(e.errno), "Atomic rename on commit failed: ${e.message}")
        }
        xh.metaFile.delete()
        return Pair(statToInfo(targetF, targetF.name), finalRel)
    }

    private fun sha256Absolute(file: File): Pair<Long, ByteArray> {
        val digest = java.security.MessageDigest.getInstance("SHA-256")
        var total = 0L
        file.inputStream().buffered(1024 * 1024).use { inp ->
            val buf = ByteArray(1024 * 1024)
            while (true) {
                val n = inp.read(buf)
                if (n <= 0) break
                digest.update(buf, 0, n)
                total += n
            }
        }
        return Pair(total, digest.digest())
    }

    override fun xferAbort(token: String) {
        synchronized(xferHandles) {
            xferHandles.remove(token)?.let { xh ->
                runCatching { if (!xh.closed) Os.close(xh.fd) }
                runCatching { xh.partFile.delete() }
                runCatching { xh.metaFile.delete() }
            }
            val metaF = metaFileFor(token)
            if (metaF.exists()) {
                runCatching {
                    val o = JSONObject(metaF.readText())
                    val pf = File(o.getString("partPath"))
                    if (pf.canonicalFile.path.startsWith(rootDir.path + "/")) pf.delete()
                }
                metaF.delete()
            }
        }
    }

    override fun xferQuery(destPath: String, totalSize: Long, expectedSha256Hex: String): Triple<Long, String, Boolean> {
        val destC = PathSanitizer.canonical(destPath)
        val keyInput = CryptoBox.concat(destC.toByteArray(Charsets.UTF_8), "|".toByteArray(), totalSize.toString().toByteArray())
        val token = CryptoBox.sha256Hex(keyInput).take(24)
        val metaF = metaFileFor(token)
        if (!metaF.exists()) return Triple(0L, token, false)
        return try {
            val o = JSONObject(metaF.readText())
            if (o.getString("destPath") != destC || o.getLong("totalSize") != totalSize || o.optString("sha256Hex", "") != expectedSha256Hex) {
                Triple(0L, token, false)
            } else {
                val pf = File(o.getString("partPath"))
                if (pf.exists()) Triple(minOf(pf.length(), totalSize), token, true) else Triple(0L, token, false)
            }
        } catch (_: Exception) { Triple(0L, token, false) }
    }

    override fun markSessionDisconnected(sessionId: String) {
        disconnectedSessions.add(sessionId)
    }

    override fun closeAllHandles() {
        for (id in handles.keys.toList()) runCatching { release(id, false) }
        for ((_, xh) in xferHandles) runCatching { if (!xh.closed) Os.close(xh.fd) }
        xferHandles.clear()
        activeTransfers.clear()
    }

    override fun startJanitor() {
        if (!janitorStarted.compareAndSet(false, true)) return
        Thread {
            while (true) {
                try {
                    Thread.sleep(10_000L)
                    val now = System.currentTimeMillis()
                    for ((id, h) in handles) {
                        if ((disconnectedSessions.contains(h.ownerSession) && now - h.lastTouchedMs > 30_000L) ||
                            now - h.lastTouchedMs > 15 * 60_000L) {
                            runCatching { release(id, false) }
                        }
                    }
                    for ((key, xh) in xferHandles) {
                        if (now - xh.lastUsedMs > 60_000L) {
                            runCatching { Os.close(xh.fd) }
                            xh.closed = true
                            xferHandles.remove(key)
                        }
                    }
                } catch (_: Throwable) { }
            }
        }.apply { isDaemon = true; name = "SAT-PosixJanitor"; start() }
    }

    override fun cleanupStaleSidecars() {
        try {
            val now = System.currentTimeMillis()
            for (f in xferMetaDir().listFiles() ?: emptyArray()) {
                if (!f.name.endsWith(".json")) continue
                if (now - f.lastModified() > 24 * 3600 * 1000L) {
                    runCatching {
                        val o = JSONObject(f.readText())
                        val pf = File(o.getString("partPath"))
                        if (pf.canonicalFile.path.startsWith(rootDir.path + "/")) pf.delete()
                    }
                    f.delete()
                }
            }
        } catch (_: Throwable) { }
    }

    private fun mapFileException(e: Exception): Int = when (e) {
        is java.nio.file.NoSuchFileException -> Status.NOENT
        is java.nio.file.FileAlreadyExistsException -> Status.EXIST
        is java.nio.file.DirectoryNotEmptyException -> Status.NOTEMPTY
        is java.nio.file.AccessDeniedException -> Status.ACCES
        else -> Status.IO
    }

    private fun mapErrno(errno: Int): Int = when (errno) {
        OsConstants.ENOENT -> Status.NOENT
        OsConstants.EEXIST -> Status.EXIST
        OsConstants.ENOTDIR -> Status.NOTDIR
        OsConstants.EISDIR -> Status.ISDIR
        OsConstants.ENOTEMPTY -> Status.NOTEMPTY
        OsConstants.EACCES, OsConstants.EPERM -> Status.ACCES
        OsConstants.EINVAL -> Status.INVAL
        OsConstants.ENOSPC -> Status.NOSPC
        OsConstants.EXDEV -> Status.EXDEV
        OsConstants.ENOSYS, OsConstants.EOPNOTSUPP -> Status.NOTSUP
        OsConstants.EBUSY -> Status.BUSY
        OsConstants.EFBIG -> Status.FBIG
        OsConstants.ENAMETOOLONG -> Status.NAMETOOLONG
        else -> Status.IO
    }

    private fun PosixHandle.targetNameUpdate(newName: String) {
        // Handled by committing against current targetFile resolved from targetPath
    }
}
