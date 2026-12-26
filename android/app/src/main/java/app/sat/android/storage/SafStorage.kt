package app.sat.android.storage

import android.app.usage.StorageStatsManager
import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.os.StatFs
import android.provider.DocumentsContract
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import android.webkit.MimeTypeMap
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
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicLong

/**
 * Storage Access Framework (SAF) storage engine.
 *
 * - Uses a user-granted `ACTION_OPEN_DOCUMENT_TREE` tree URI for shared storage root (persisted read+write).
 * - Resolves paths via batched `DocumentsContract` child queries cached with a short TTL.
 * - Performs random access via real file descriptors from `ParcelFileDescriptor` (`Os.pread` / `Os.pwrite`).
 * - Never overwrites an existing file in place: writable opens write into a `.sat-write-*` staging file in the
 *   same directory and commit via atomic backup-swap `renameDocument` only on successful release/flush.
 * - Exposes resumable verified transfers (`.sat-xfer-*.part` + app-private JSON sidecars) with SHA-256 checks.
 */
class SafStorage(private val context: Context) : StorageBackend {

    companion object {
        private const val TAG = "SAT-Storage"
        private const val PREFS_NAME = "sat_storage_prefs"
        private const val PREF_TREE_URI = "root_tree_uri"
        private const val PREF_TREE_URIS = "root_tree_uris"
        private val PROJECTION = arrayOf(
            DocumentsContract.Document.COLUMN_DOCUMENT_ID,
            DocumentsContract.Document.COLUMN_DISPLAY_NAME,
            DocumentsContract.Document.COLUMN_MIME_TYPE,
            DocumentsContract.Document.COLUMN_SIZE,
            DocumentsContract.Document.COLUMN_LAST_MODIFIED,
            DocumentsContract.Document.COLUMN_FLAGS
        )
        const val DEFAULT_CACHE_TTL_MS = 2_000L
        const val ORPHAN_HANDLE_GRACE_MS = 30_000L

        fun mimeForName(name: String): String {
            val dot = name.lastIndexOf('.')
            if (dot >= 0 && dot < name.length - 1) {
                val ext = name.substring(dot + 1).lowercase()
                MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext)?.let { return it }
            }
            return "application/octet-stream"
        }
    }

    private val appContext = context.applicationContext
    private val resolver: ContentResolver get() = appContext.contentResolver
    private val prefs = appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
    private val lock = Any()

    @Volatile
    var cacheTtlMs: Long = DEFAULT_CACHE_TTL_MS

    private val handleCounter = AtomicLong(1000)
    private val openHandles = ConcurrentHashMap<Long, OpenHandle>()
    private val xferHandles = ConcurrentHashMap<String, XferHandle>()
    private val dirCache = ConcurrentHashMap<String, CachedDir>()
    private val disconnectedSessions = java.util.Collections.newSetFromMap(ConcurrentHashMap<String, Boolean>())

    // Activity reporting for Android UI (bounded maps, updated under lock)
    data class ActiveTransfer(
        val id: String,
        val path: String,
        val direction: String,
        val totalBytes: Long,
        val transferredBytes: Long,
        val startedAtMs: Long,
        val lastUpdateMs: Long
    )

    private val activeTransfers = ConcurrentHashMap<String, ActiveTransfer>()
    private val completedBytesWindow = java.util.ArrayDeque<LongArray>() // [timestampMs, bytes]

    fun recordTransferDelta(handleKey: String, path: String, direction: String, totalSize: Long, deltaBytes: Long) {
        val now = System.currentTimeMillis()
        val prev = activeTransfers[handleKey]
        val done = (prev?.transferredBytes ?: 0L) + deltaBytes
        activeTransfers[handleKey] = ActiveTransfer(
            id = handleKey,
            path = path,
            direction = direction,
            totalBytes = totalSize,
            transferredBytes = done,
            startedAtMs = prev?.startedAtMs ?: now,
            lastUpdateMs = now
        )
        synchronized(completedBytesWindow) {
            completedBytesWindow.addLast(longArrayOf(now, deltaBytes))
            pruneWindowLocked(now)
        }
    }

    private fun pruneWindowLocked(now: Long) {
        while (completedBytesWindow.isNotEmpty() && now - completedBytesWindow.first()[0] > 3_000L) {
            completedBytesWindow.removeFirst()
        }
    }

    override fun finishTransfer(handleKey: String) {
        activeTransfers.remove(handleKey)
    }

    override fun getTransferSnapshot(): Triple<List<ActiveTransfer>, Double, Int> {
        val now = System.currentTimeMillis()
        activeTransfers.entries.removeIf { now - it.value.lastUpdateMs > 10_000L }
        val rate = synchronized(completedBytesWindow) {
            pruneWindowLocked(now)
            val bytes = completedBytesWindow.sumOf { it[1] }
            bytes / 3.0
        }
        val list = activeTransfers.values.sortedBy { it.startedAtMs }
        return Triple(list, rate, openHandles.size)
    }

    // -------------------------------------------------------------------------
    // SAF root and tree URIs
    // -------------------------------------------------------------------------

    fun treeUriString(): String? = treeUriStrings().firstOrNull()

    fun treeUriStrings(): List<String> {
        val set = prefs.getStringSet(PREF_TREE_URIS, null)
        val list = LinkedHashSet<String>()
        if (set != null) list.addAll(set)
        prefs.getString(PREF_TREE_URI, null)?.let { list.add(it) }
        return list.filter { uriHasPermission(it) }.toList()
    }

    private fun uriHasPermission(uriStr: String): Boolean {
        val uri = Uri.parse(uriStr)
        return resolver.persistedUriPermissions.any { it.uri == uri && it.isReadPermission && it.isWritePermission }
    }

    override fun describeMode(): String = "Scoped Storage (SAF multi-folder)"

    override fun hasStorageAccess(): Boolean = treeUriStrings().isNotEmpty()

    fun saveTreeUri(treeUri: Uri): Boolean {
        return try {
            val takeFlags = Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
            resolver.takePersistableUriPermission(treeUri, takeFlags)
            val list = LinkedHashSet(treeUriStrings())
            list.add(treeUri.toString())
            prefs.edit().putStringSet(PREF_TREE_URIS, list).putString(PREF_TREE_URI, list.first()).apply()
            dirCache.clear()
            true
        } catch (e: SecurityException) {
            android.util.Log.e(TAG, "Failed to take persistable URI permission", e)
            false
        }
    }

    fun removeTreeUri(uriStr: String) {
        val uri = Uri.parse(uriStr)
        runCatching {
            resolver.releasePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
        }
        val list = LinkedHashSet(treeUriStrings().filter { it != uriStr })
        prefs.edit().putStringSet(PREF_TREE_URIS, list).apply()
        dirCache.clear()
    }

    fun clearTreeUri() {
        for (uriStr in treeUriStrings()) {
            runCatching {
                resolver.releasePersistableUriPermission(Uri.parse(uriStr), Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
            }
        }
        prefs.edit().remove(PREF_TREE_URI).remove(PREF_TREE_URIS).apply()
        closeAllHandles()
        dirCache.clear()
    }

    private fun documentUri(docId: String, treeUri: Uri? = null): Uri {
        val t = treeUri ?: Uri.parse(treeUriString() ?: throw SatException(Status.ACCES, "Storage not granted"))
        return DocumentsContract.buildDocumentUriUsingTree(t, docId)
    }

    data class EntryRecord(
        val docId: String,
        val name: String,
        val isDir: Boolean,
        val size: Long,
        val mtimeMs: Long,
        val flags: Int,
        val uri: Uri,
        val treeUri: Uri
    ) {
        fun toEntryInfo(): EntryInfo = EntryInfo(
            name = name,
            kind = if (isDir) EntryKind.DIR else EntryKind.FILE,
            size = if (isDir) 0L else size,
            mtimeMs = mtimeMs,
            mode = if (isDir) DEFAULT_DIR_MODE else DEFAULT_FILE_MODE
        )
    }

    private class CachedDir(
        val fetchedAtMs: Long,
        val sortedVisible: List<EntryRecord>,
        val byName: Map<String, EntryRecord>
    )

    private fun isFullRootGranted(): Boolean {
        return treeUriStrings().any { DocumentsContract.getTreeDocumentId(Uri.parse(it)) == "primary:" }
    }

    private fun rootDocIdOf(treeUri: Uri): String = DocumentsContract.getTreeDocumentId(treeUri)

    private fun cacheKey(parentDocId: String, treeUri: Uri): String = "$treeUri|$parentDocId"

    private fun virtualNameForTree(treeUri: Uri): String {
        val docId = rootDocIdOf(treeUri)
        val rel = if (docId.contains(':')) docId.substringAfter(':') else docId
        if (rel.isBlank() || rel == "/") return "Internal Storage"
        val last = rel.trimEnd('/').substringAfterLast('/')
        return last.ifBlank { "Storage" }
    }

    private fun queryChildMap(parentDocId: String, treeUri: Uri): Map<String, EntryRecord> {
        val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, parentDocId)
        val map = LinkedHashMap<String, EntryRecord>()
        try {
            resolver.query(childrenUri, PROJECTION, null, null, null)?.use { cursor ->
                val idIdx = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_DOCUMENT_ID)
                val nameIdx = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_DISPLAY_NAME)
                val mimeIdx = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_MIME_TYPE)
                val sizeIdx = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_SIZE)
                val mtimeIdx = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_LAST_MODIFIED)
                val flagsIdx = cursor.getColumnIndex(DocumentsContract.Document.COLUMN_FLAGS)
                if (idIdx < 0 || nameIdx < 0) return map
                while (cursor.moveToNext()) {
                    val docId = cursor.getString(idIdx) ?: continue
                    val name = cursor.getString(nameIdx) ?: continue
                    val mime = if (mimeIdx >= 0) cursor.getString(mimeIdx) else null
                    val isDir = mime == DocumentsContract.Document.MIME_TYPE_DIR
                    val size = if (sizeIdx >= 0 && !cursor.isNull(sizeIdx)) cursor.getLong(sizeIdx) else 0L
                    val mtime = if (mtimeIdx >= 0 && !cursor.isNull(mtimeIdx)) cursor.getLong(mtimeIdx) else 0L
                    val flags = if (flagsIdx >= 0) cursor.getInt(flagsIdx) else 0
                    val uri = DocumentsContract.buildDocumentUriUsingTree(treeUri, docId)
                    map[name] = EntryRecord(docId, name, isDir, size, mtime, flags, uri, treeUri)
                }
            } ?: throw SatException(Status.NOENT, "Directory no longer exists: $parentDocId")
        } catch (se: SecurityException) {
            throw SatException(Status.ACCES, "Storage permission denied for directory")
        } catch (se: SatException) {
            throw se
        } catch (e: Exception) {
            throw SatException(Status.IO, "Failed listing directory: ${e.message}")
        }
        return map
    }

    private fun treeRootRecord(treeUri: Uri, virtualName: String): EntryRecord {
        val docId = rootDocIdOf(treeUri)
        val uri = documentUri(docId, treeUri)
        val now = System.currentTimeMillis()
        var sz = 0L
        var mt = now
        var isDir = true
        try {
            resolver.query(uri, PROJECTION, null, null, null)?.use { c ->
                if (c.moveToFirst()) {
                    val mIdx = c.getColumnIndex(DocumentsContract.Document.COLUMN_MIME_TYPE)
                    val sIdx = c.getColumnIndex(DocumentsContract.Document.COLUMN_SIZE)
                    val tIdx = c.getColumnIndex(DocumentsContract.Document.COLUMN_LAST_MODIFIED)
                    if (mIdx >= 0) isDir = c.getString(mIdx) == DocumentsContract.Document.MIME_TYPE_DIR
                    if (sIdx >= 0 && !c.isNull(sIdx)) sz = c.getLong(sIdx)
                    if (tIdx >= 0 && !c.isNull(tIdx)) mt = c.getLong(tIdx)
                }
            }
        } catch (_: Exception) { }
        return EntryRecord(docId, virtualName, isDir, sz, mt, 0, uri, treeUri)
    }

    private fun cachedDir(parentDocId: String, treeUri: Uri, forceRefresh: Boolean = false): CachedDir {
        val now = System.currentTimeMillis()
        val key = cacheKey(parentDocId, treeUri)
        if (!forceRefresh) {
            val c = dirCache[key]
            if (c != null && now - c.fetchedAtMs < cacheTtlMs) return c
        }
        val map = queryChildMap(parentDocId, treeUri)
        val sorted = map.values
            .filter { !PathSanitizer.isInternalName(it.name) }
            .sortedWith { a, b ->
                val c = a.name.compareTo(b.name, ignoreCase = true)
                if (c != 0) c else a.name.compareTo(b.name)
            }
        val cd = CachedDir(now, sorted, map)
        if (dirCache.size > 512) dirCache.clear()
        dirCache[key] = cd
        return cd
    }

    private fun virtualRootDir(): CachedDir {
        val now = System.currentTimeMillis()
        val key = "virtual-root"
        val c = dirCache[key]
        if (c != null && now - c.fetchedAtMs < cacheTtlMs) return c
        val map = LinkedHashMap<String, EntryRecord>()
        val usedNames = HashSet<String>()
        val trees = treeUriStrings().sorted()
        for (t in trees) {
            val tu = Uri.parse(t)
            val baseName = virtualNameForTree(tu)
            val name = PathSanitizer.uniqueName(baseName) { usedNames.contains(it) }
            usedNames.add(name)
            map[name] = treeRootRecord(tu, name)
        }
        val sorted = map.values.sortedWith { a, b -> a.name.compareTo(b.name, ignoreCase = true) }
        val cd = CachedDir(now, sorted, map)
        dirCache[key] = cd
        return cd
    }

    private fun invalidateDir(parentDocId: String) {
        dirCache.remove(parentDocId)
        dirCache.remove("virtual-root")
        val suffix = "|$parentDocId"
        val keys = dirCache.keys.filter { it.endsWith(suffix) }.toList()
        for (k in keys) dirCache.remove(k)
    }

    private fun invalidatePathCaches(path: String) {
        dirCache.clear()
    }

    data class Resolved(
        val docId: String,
        val uri: Uri,
        val parentDocId: String,
        val record: EntryRecord,
        val treeUri: Uri
    )

    private fun findByNameOrStat(parentDocId: String, treeUri: Uri, name: String): EntryRecord? {
        val cd = cachedDir(parentDocId, treeUri)
        cd.byName[name]?.let { return it }
        return cachedDir(parentDocId, treeUri, forceRefresh = true).byName[name]
    }

    private fun isShareTreeRoot(rec: EntryRecord, segs: List<String>): Boolean {
        if (segs.size != 1 || isFullRootGranted()) return false
        return rec.docId == rootDocIdOf(rec.treeUri)
    }

    private fun resolveSegments(segments: List<String>): Resolved {
        val trees = treeUriStrings()
        if (trees.isEmpty()) throw SatException(Status.ACCES, "Storage access has not been granted on the phone")

        if (segments.isEmpty()) {
            if (isFullRootGranted()) {
                val tu = trees.map { Uri.parse(it) }.first { rootDocIdOf(it) == "primary:" }
                val rec = treeRootRecord(tu, "storage")
                return Resolved(rec.docId, rec.uri, rec.docId, rec, tu)
            }
            val vr = virtualRootDir()
            val fallbackTree = Uri.parse(trees.first())
            val rec = EntryRecord("virtual-root", "storage", true, 0L, System.currentTimeMillis(), 0, Uri.EMPTY, vr.sortedVisible.firstOrNull()?.treeUri ?: fallbackTree)
            return Resolved("virtual-root", Uri.EMPTY, "virtual-root", rec, rec.treeUri)
        }

        var currentTree: Uri
        var currentDocId: String
        var currentRec: EntryRecord
        var parentDocId: String
        var idx: Int

        if (isFullRootGranted()) {
            val tu = trees.map { Uri.parse(it) }.first { rootDocIdOf(it) == "primary:" }
            currentTree = tu
            currentDocId = rootDocIdOf(tu)
            currentRec = treeRootRecord(tu, "storage")
            parentDocId = currentDocId
            idx = 0
        } else {
            val vr = virtualRootDir()
            val top = vr.byName[segments.first()]
                ?: throw SatException(Status.NOENT, "Folder '${segments.first()}' is not in SAT shared folders (add it in SAT app or enable All files access)")
            currentTree = top.treeUri
            currentDocId = top.docId
            currentRec = top
            parentDocId = top.docId
            idx = 1
            if (segments.size == 1) {
                return Resolved(currentDocId, currentRec.uri, parentDocId, currentRec, currentTree)
            }
        }

        while (idx < segments.size) {
            val seg = segments[idx]
            if (!currentRec.isDir) throw SatException(Status.NOTDIR, "Not a directory: ${currentRec.name}")
            val child = findByNameOrStat(currentDocId, currentTree, seg)
                ?: throw SatException(Status.NOENT, "No such file or directory: ${segments.joinToString("/")}")
            parentDocId = currentDocId
            currentDocId = child.docId
            currentRec = child
            currentTree = child.treeUri
            idx++
        }
        return Resolved(currentDocId, currentRec.uri, parentDocId, currentRec, currentTree)
    }

    override fun stat(path: String, clientView: Boolean): EntryInfo {
        val segs = if (clientView) PathSanitizer.clientSegments(path) else PathSanitizer.segments(path)
        val r = resolveSegments(segs)
        var rec = r.record
        if (path != "/" && segs.isNotEmpty() && !isShareTreeRoot(rec, segs) && !rec.isDir && rec.size <= 0L) {
            val realSize = safeFdSize(rec.uri, rec.size)
            if (realSize != rec.size) rec = rec.copy(size = realSize)
        }
        val info = rec.toEntryInfo()
        if (segs.isEmpty()) {
            return info.copy(kind = EntryKind.DIR, size = 0L, mode = DEFAULT_DIR_MODE)
        }
        if (isShareTreeRoot(rec, segs)) {
            return info.copy(name = segs.first(), kind = EntryKind.DIR, size = 0L, mode = DEFAULT_DIR_MODE)
        }
        return info
    }

    private fun safeFdSize(uri: Uri, fallback: Long): Long {
        return try {
            resolver.openFileDescriptor(uri, "r")?.use { pfd ->
                Os.fstat(pfd.fileDescriptor).st_size
            } ?: fallback
        } catch (_: Exception) {
            fallback
        }
    }

    override fun readdir(path: String, offsetIndex: Int, maxCount: Int): Triple<List<EntryInfo>, Boolean, Int> {
        val segs = PathSanitizer.clientSegments(path)
        val r = resolveSegments(segs)
        if (!r.record.isDir) throw SatException(Status.NOTDIR, "Not a directory: $path")
        val cd = if (path == "/" && !isFullRootGranted()) virtualRootDir() else cachedDir(r.docId, r.treeUri)
        val all = cd.sortedVisible
        val start = offsetIndex.coerceIn(0, all.size)
        val limit = if (maxCount <= 0) 4096 else minOf(maxCount, 16384)
        val end = minOf(all.size, start + limit)
        val page = ArrayList<EntryInfo>(end - start)
        for (i in start until end) {
            val rec = all[i]
            page.add(rec.toEntryInfo())
        }
        val hasMore = end < all.size
        return Triple(page, hasMore, end)
    }

    // -------------------------------------------------------------------------
    // Open handles, random-access I/O, and staged atomic commits
    // -------------------------------------------------------------------------

    class OpenHandle(
        val id: Long,
        val pfd: ParcelFileDescriptor,
        val writable: Boolean,
        val directNewFile: Boolean = false,
        @Volatile var logicalSize: Long,
        var targetPath: String,
        var targetName: String,
        val targetParentDocId: String,
        val stagingUri: Uri?,
        val stagingDocId: String?,
        val originalRec: EntryRecord?,
        val treeUri: Uri,
        val ownerSession: String,
        @Volatile var lastTouchedMs: Long = System.currentTimeMillis(),
        @Volatile var closed: Boolean = false,
        @Volatile var committed: Boolean = false
    ) {
        val lock = Any()
        val fd get() = pfd.fileDescriptor
    }

    override fun open(path: String, openMode: Int, conflictPolicy: Int, sessionId: String): Pair<Long, Pair<EntryInfo, String>> {
        val segs = PathSanitizer.clientSegments(path)
        if (segs.isEmpty()) throw SatException(Status.ISDIR, "Cannot open storage root as a file")
        val writable = (openMode and OpenFlag.WRITE) != 0
        val truncate = (openMode and OpenFlag.TRUNCATE) != 0
        val create = (openMode and OpenFlag.CREATE) != 0
        val exclusive = (openMode and OpenFlag.EXCLUSIVE) != 0
        val append = (openMode and OpenFlag.APPEND) != 0

        if (!writable) {
            val r = resolveSegments(segs)
            if (r.record.isDir) throw SatException(Status.ISDIR, "Cannot open a directory for reading: $path")
            val pfd = try {
                resolver.openFileDescriptor(r.uri, "r")
            } catch (se: SecurityException) {
                throw SatException(Status.ACCES, "Permission denied reading file")
            } ?: throw SatException(Status.IO, "Could not open file descriptor")
            val size = try { Os.fstat(pfd.fileDescriptor).st_size } catch (_: Exception) { r.record.size }
            val id = handleCounter.getAndIncrement()
            val handle = OpenHandle(
                id = id, pfd = pfd, writable = false, logicalSize = size,
                targetPath = PathSanitizer.canonical(path), targetName = r.record.name,
                targetParentDocId = r.parentDocId, stagingUri = null, stagingDocId = null,
                originalRec = r.record, treeUri = r.treeUri, ownerSession = sessionId
            )
            openHandles[id] = handle
            return Pair(id, Pair(EntryInfo(r.record.name, EntryKind.FILE, size, r.record.mtimeMs, DEFAULT_FILE_MODE), handle.targetPath))
        }

        // Writable open — resolve parent first so we can stage inside the same directory
        val parentSegs = segs.dropLast(1)
        val parentResolved = resolveSegments(parentSegs)
        if (!parentResolved.record.isDir) throw SatException(Status.NOTDIR, "Parent is not a directory")

        var targetName = segs.last()
        var existing = findByNameOrStat(parentResolved.docId, parentResolved.treeUri, targetName)

        if (existing != null && conflictPolicy == ConflictPolicy.KEEP_BOTH && !truncate) {
            val unique = PathSanitizer.uniqueName(targetName) { findByNameOrStat(parentResolved.docId, parentResolved.treeUri, it) != null }
            targetName = unique
            existing = null
        }

        if (existing != null && exclusive && create) {
            throw SatException(Status.EXIST, "File already exists: $path")
        }
        if (existing != null && existing.isDir) throw SatException(Status.ISDIR, "Is a directory: $path")

        if (existing == null && !create) {
            throw SatException(Status.NOENT, "No such file or directory: $path")
        }

        if (existing != null && conflictPolicy == ConflictPolicy.SKIP && !truncate) {
            throw SatException(Status.CONFLICT, "File exists and conflict policy is Skip: $path")
        }

        var effectiveParentDocId = parentResolved.docId
        if (existing == null && conflictPolicy == ConflictPolicy.KEEP_BOTH) {
            // KEEP_BOTH for OPEN on nonexistent file is just the desired name (nothing conflicts)
        }

        if (existing == null) {
            // New file: create real target document immediately so path-based open/stat/rename work right away
            val (createdUri, createdName) = createChild(parentResolved.record, targetName, mimeForName(targetName), isDir = false)
            val directPfd = resolver.openFileDescriptor(createdUri, "rw") ?: throw SatException(Status.IO, "Could not open new file")
            val actualTargetPath = PathSanitizer.join(if (parentSegs.isEmpty()) "/" else "/" + parentSegs.joinToString("/"), targetName)
            val id = handleCounter.getAndIncrement()
            openHandles[id] = OpenHandle(
                id = id, pfd = directPfd, writable = true, directNewFile = true, logicalSize = 0L,
                targetPath = actualTargetPath, targetName = createdName,
                targetParentDocId = parentResolved.docId, stagingUri = null, stagingDocId = null,
                originalRec = null, treeUri = parentResolved.treeUri, ownerSession = sessionId
            )
            val info = EntryInfo(createdName, EntryKind.FILE, 0L, System.currentTimeMillis(), DEFAULT_FILE_MODE)
            return Pair(id, Pair(info, actualTargetPath))
        }

        // Existing file overwrite: use staging file for atomic commit
        val tmpName = ".sat-write-${UUID.randomUUID().toString().replace("-", "")}"
        val stagedUri = createChild(parentResolved.record, tmpName, "application/octet-stream", isDir = false).first
        val stagedDocId = try { DocumentsContract.getDocumentId(stagedUri) } catch (_: Exception) { null }

        val stagePfd = try {
            resolver.openFileDescriptor(stagedUri, "rw")
        } catch (e: Exception) {
            runCatching { DocumentsContract.deleteDocument(resolver, stagedUri) }
            throw SatException(Status.IO, "Could not open staging file: ${e.message}")
        } ?: run {
            runCatching { DocumentsContract.deleteDocument(resolver, stagedUri) }
            throw SatException(Status.IO, "Could not open staging file descriptor")
        }

        var initialSize = 0L
        try {
            if (existing != null && !truncate) {
                // Local phone-flash copy of existing content so partial/random writes preserve untouched regions
                initialSize = copyDocumentToFd(existing.uri, stagePfd.fileDescriptor, existing.size)
            }
            if (append && initialSize > 0) {
                // APPEND only changes initial logicalSize; subsequent writes carry explicit offsets
            }
            Os.ftruncate(stagePfd.fileDescriptor, initialSize)
        } catch (e: Exception) {
            runCatching { stagePfd.close() }
            runCatching { DocumentsContract.deleteDocument(resolver, stagedUri) }
            throw SatException(Status.IO, "Failed preparing staging copy: ${e.message}")
        }

        val actualTargetPath = if (segs.size == 1) "/$targetName" else "/${segs.dropLast(1).joinToString("/")}/$targetName"
        val effectiveSize = if (existing != null) initialSize else 0L
        val id = handleCounter.getAndIncrement()
        val handle = OpenHandle(
            id = id, pfd = stagePfd, writable = true, logicalSize = initialSize,
            targetPath = actualTargetPath, targetName = targetName,
            targetParentDocId = effectiveParentDocId, stagingUri = stagedUri, stagingDocId = stagedDocId,
            originalRec = existing, treeUri = parentResolved.treeUri, ownerSession = sessionId
        )
        openHandles[id] = handle
        val info = EntryInfo(targetName, EntryKind.FILE, initialSize, System.currentTimeMillis(), DEFAULT_FILE_MODE)
        return Pair(id, Pair(info, actualTargetPath))
    }

    private fun copyDocumentToFd(sourceUri: Uri, destFd: java.io.FileDescriptor, expectedSize: Long): Long {
        resolver.openFileDescriptor(sourceUri, "r")?.use { srcPfd ->
            val buf = ByteArray(256 * 1024)
            var offset = 0L
            while (true) {
                val n = try {
                    Os.pread(srcPfd.fileDescriptor, buf, 0, buf.size, offset)
                } catch (e: ErrnoException) {
                    throw SatException(Status.IO, "Local read failed: ${e.message}")
                }
                if (n <= 0) break
                var wOff = 0
                while (wOff < n) {
                    val w = Os.pwrite(destFd, buf, wOff, n - wOff, offset + wOff)
                    wOff += w
                }
                offset += n
            }
            return offset
        } ?: throw SatException(Status.IO, "Could not open source for local staging copy")
    }

    override fun read(handleId: Long, offset: Long, length: Int): ByteArray {
        if (length < 0 || length > 4 * 1024 * 1024) throw SatException(Status.INVAL, "Invalid read length $length")
        if (offset < 0) throw SatException(Status.INVAL, "Negative read offset")
        val h = openHandles[handleId] ?: throw SatException(Status.NOENT, "Unknown file handle $handleId")
        synchronized(h.lock) {
            if (h.closed) throw SatException(Status.NOENT, "File handle already closed")
            h.lastTouchedMs = System.currentTimeMillis()
            val size = h.logicalSize
            if (offset >= size) return ByteArray(0)
            val want = minOf(length.toLong(), size - offset).toInt()
            val buf = ByteArray(want)
            var total = 0
            try {
                while (total < want) {
                    val n = Os.pread(h.fd, buf, total, want - total, offset + total)
                    if (n <= 0) break
                    total += n
                }
            } catch (e: ErrnoException) {
                throw SatException(mapErrno(e.errno), "Read failed: ${e.message}")
            }
            // Update directory-tracked activity (never block I/O on UI reporting)
            if (total > 0) recordTransferDelta("h$handleId", h.targetPath, "download", size, total.toLong())
            return if (total == want) buf else buf.copyOf(total)
        }
    }

    override fun write(handleId: Long, offset: Long, data: ByteArray): Long {
        if (offset < 0) throw SatException(Status.INVAL, "Negative write offset")
        val h = openHandles[handleId] ?: throw SatException(Status.NOENT, "Unknown file handle $handleId")
        synchronized(h.lock) {
            if (h.closed || !h.writable) throw SatException(Status.ACCES, "Handle is not writable")
            h.lastTouchedMs = System.currentTimeMillis()
            var wOff = 0
            try {
                while (wOff < data.size) {
                    val n = Os.pwrite(h.fd, data, wOff, data.size - wOff, offset + wOff)
                    if (n <= 0) throw SatException(Status.IO, "Short pwrite returned $n")
                    wOff += n
                }
            } catch (e: ErrnoException) {
                throw SatException(mapErrno(e.errno), "Write failed: ${e.message}")
            } catch (e: SatException) {
                throw e
            }
            h.logicalSize = maxOf(h.logicalSize, offset + data.size)
            recordTransferDelta("h$handleId", h.targetPath, "upload", h.logicalSize, data.size.toLong())
            return data.size.toLong()
        }
    }

    override fun flush(handleId: Long): EntryInfo {
        val h = openHandles[handleId] ?: throw SatException(Status.NOENT, "Unknown file handle $handleId")
        synchronized(h.lock) {
            if (h.closed) throw SatException(Status.NOENT, "File handle already closed")
            h.lastTouchedMs = System.currentTimeMillis()
            if (h.writable) {
                try {
                    Os.ftruncate(h.fd, h.logicalSize)
                    safeFsync(h.fd)
                } catch (e: ErrnoException) {
                    throw SatException(mapErrno(e.errno), "Flush failed: ${e.message}")
                }
                return EntryInfo(h.targetName, EntryKind.FILE, h.logicalSize, System.currentTimeMillis(), DEFAULT_FILE_MODE)
            }
            return EntryInfo(h.targetName, EntryKind.FILE, h.logicalSize, h.originalRec?.mtimeMs ?: 0L, DEFAULT_FILE_MODE)
        }
    }

    override fun release(handleId: Long, commit: Boolean): Pair<EntryInfo, String> {
        val h = openHandles.remove(handleId) ?: throw SatException(Status.NOENT, "Unknown file handle $handleId")
        finishTransfer("h$handleId")
        synchronized(h.lock) {
            if (h.closed) return Pair(EntryInfo(h.targetName, EntryKind.FILE, h.logicalSize, System.currentTimeMillis(), DEFAULT_FILE_MODE), h.targetPath)
            h.closed = true
            if (!h.writable) {
                runCatching { h.pfd.close() }
                return Pair(h.originalRec?.toEntryInfo() ?: stat(h.targetPath), h.targetPath)
            }
            if (h.directNewFile) {
                if (commit) {
                    runCatching { Os.ftruncate(h.fd, h.logicalSize); safeFsync(h.fd) }
                    runCatching { h.pfd.close() }
                    val info = try { stat(h.targetPath) } catch (_: Exception) { EntryInfo(h.targetName, EntryKind.FILE, h.logicalSize, System.currentTimeMillis(), DEFAULT_FILE_MODE) }
                    invalidateDir(h.targetParentDocId)
                    return Pair(info, h.targetPath)
                } else {
                    runCatching { h.pfd.close() }
                    runCatching { stat(h.targetPath); val r = resolveSegments(PathSanitizer.segments(h.targetPath)); DocumentsContract.deleteDocument(resolver, r.uri) }
                    invalidateDir(h.targetParentDocId)
                    return Pair(EntryInfo(h.targetName, EntryKind.FILE, 0L, System.currentTimeMillis(), DEFAULT_FILE_MODE), h.targetPath)
                }
            }

            if (!commit) {
                runCatching { h.pfd.close() }
                runCatching { h.stagingUri?.let { DocumentsContract.deleteDocument(resolver, it) } }
                invalidateDir(h.targetParentDocId)
                val original = runCatching { stat(h.targetPath) }.getOrElse {
                    h.originalRec?.toEntryInfo() ?: EntryInfo(h.targetName, EntryKind.FILE, 0, System.currentTimeMillis(), DEFAULT_FILE_MODE)
                }
                return Pair(original, h.targetPath)
            }
            return commitStagingLocked(h)
        }
    }

    private fun commitStagingLocked(h: OpenHandle): Pair<EntryInfo, String> {
        var stageOpen = true
        try {
            Os.ftruncate(h.fd, h.logicalSize)
            safeFsync(h.fd)
        } catch (e: ErrnoException) {
            runCatching { h.pfd.close() }
            stageOpen = false
            runCatching { h.stagingUri?.let { DocumentsContract.deleteDocument(resolver, it) } }
            throw SatException(mapErrno(e.errno), "Flush before commit failed: ${e.message}")
        } finally {
            if (stageOpen) {
                runCatching { h.pfd.close() }
                stageOpen = false
            }
        }

        val stagedUri = h.stagingUri ?: throw SatException(Status.IO, "Missing staging URI")
        val newName = PathSanitizer.basename(h.targetPath)
        val parentSegs = PathSanitizer.segments(h.targetPath).dropLast(1)
        val parentDocId = try { resolveSegments(parentSegs).docId } catch (_: Exception) { h.targetParentDocId }
        val parentPath = if (parentSegs.isEmpty()) "/" else "/" + parentSegs.joinToString("/")
        val finalPath = if (parentPath == "/") "/$newName" else "$parentPath/$newName"

        // Verify target kind before replacing (never replace a directory with a file)
        val currentTarget = findByNameOrStat(h.targetParentDocId, h.treeUri, newName)
        if (currentTarget != null && currentTarget.isDir) {
            runCatching { DocumentsContract.deleteDocument(resolver, stagedUri) }
            throw SatException(Status.ISDIR, "Target is a directory: $finalPath")
        }

        atomicRenameIntoPlace(stagedUri, h.targetParentDocId, parentDocId, newName, overwrite = true, treeUri = h.treeUri)
        invalidateDir(h.targetParentDocId)
        invalidateDir(parentDocId)
        h.committed = true
        val finalInfo = try {
            stat(finalPath)
        } catch (_: Exception) {
            EntryInfo(newName, EntryKind.FILE, h.logicalSize, System.currentTimeMillis(), DEFAULT_FILE_MODE)
        }
        return Pair(finalInfo, finalPath)
    }

    override fun markSessionDisconnected(sessionId: String) {
        disconnectedSessions.add(sessionId)
    }

    fun closeOrphanedHandlesForSession(sessionId: String, forceAll: Boolean = false) {
        val now = System.currentTimeMillis()
        for ((id, h) in openHandles) {
            if (h.ownerSession != sessionId) continue
            if (forceAll || now - h.lastTouchedMs > ORPHAN_HANDLE_GRACE_MS) {
                runCatching { release(id, commit = false) }
            }
        }
    }

    private fun janitorTick() {
        val now = System.currentTimeMillis()
        for ((id, h) in openHandles) {
            // Clean uncommitted handles from disconnected sockets after grace, and leaked handles after 15 min
            if ((disconnectedSessions.contains(h.ownerSession) && now - h.lastTouchedMs > ORPHAN_HANDLE_GRACE_MS) ||
                (now - h.lastTouchedMs > 15 * 60_000L)) {
                runCatching { release(id, commit = false) }
            }
        }
        // Close idle resumable transfer handles after 60s; sidecar + .part stay on disk for resume
        for ((key, xh) in xferHandles) {
            if (now - xh.lastUsedMs > 60_000L) {
                synchronized(xh.lock) {
                    if (now - xh.lastUsedMs > 60_000L) {
                        runCatching { xh.pfd.close() }
                        xh.closed = true
                        xferHandles.remove(key)
                    }
                }
            }
        }
    }

    private val janitorStarted = java.util.concurrent.atomic.AtomicBoolean(false)

    override fun startJanitor() {
        if (!janitorStarted.compareAndSet(false, true)) return
        Thread {
            while (true) {
                try {
                    Thread.sleep(10_000L)
                    janitorTick()
                } catch (_: InterruptedException) {
                    break
                } catch (_: Throwable) {
                    // Never let janitor thread die
                }
            }
        }.apply { isDaemon = true; name = "SAT-StorageJanitor"; start() }
    }

    override fun closeAllHandles() {
        for (id in openHandles.keys.toList()) {
            runCatching { release(id, commit = false) }
        }
        for ((_, xh) in xferHandles) {
            runCatching { xh.pfd.close() }
        }
        xferHandles.clear()
        activeTransfers.clear()
    }

    // -------------------------------------------------------------------------
    // Namespace operations
    // -------------------------------------------------------------------------

    private fun currentTreeForDocId(docId: String): Uri {
        for (t in treeUriStrings()) {
            val tu = Uri.parse(t)
            val rootId = rootDocIdOf(tu)
            if (docId == rootId || docId.startsWith(rootId.trimEnd(':') + ":")) return tu
        }
        return Uri.parse(treeUriStrings().firstOrNull() ?: "")
    }

    private fun createChild(parentRec: EntryRecord, name: String, mime: String, isDir: Boolean): Pair<Uri, String> {
        if (!parentRec.isDir) throw SatException(Status.NOTDIR, "Parent is not a directory")
        val uri = try {
            DocumentsContract.createDocument(resolver, parentRec.uri, mime, name)
        } catch (se: SecurityException) {
            throw SatException(Status.ACCES, "Storage permission denied creating '$name'")
        } catch (e: Exception) {
            throw SatException(Status.IO, "createDocument failed for '$name': ${e.message}")
        } ?: throw SatException(Status.NOENT, "Storage provider rejected creating '$name'")

        // Read back actual display name and doc id (some providers append " (1)" on collision)
        val actualName = queryDisplayName(uri) ?: name
        invalidateDir(parentRec.docId)
        return Pair(uri, actualName)
    }

    private fun queryDisplayName(uri: Uri): String? {
        return try {
            resolver.query(uri, arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME), null, null, null)?.use { c ->
                if (c.moveToFirst()) c.getString(0) else null
            }
        } catch (_: Exception) {
            null
        }
    }


    private fun atomicRenameIntoPlace(sourceUri: Uri, sourceParentDocId: String, targetParentDocId: String, targetName: String, overwrite: Boolean, treeUri: Uri) {
        var effectiveSourceUri = sourceUri
        if (sourceParentDocId != targetParentDocId) {
            val moved = try {
                DocumentsContract.moveDocument(resolver, effectiveSourceUri, documentUri(sourceParentDocId, treeUri), documentUri(targetParentDocId, treeUri))
            } catch (e: Exception) {
                null
            }
            if (moved != null) {
                effectiveSourceUri = moved
            } else {
                throw SatException(Status.IO, "Could not move staged file to destination directory")
            }
        }

        val targetUri = resolveTargetChildUri(targetParentDocId, treeUri, targetName)
        if (targetUri == null) {
            val renamed = DocumentsContract.renameDocument(resolver, effectiveSourceUri, targetName)
            if (renamed == null) throw SatException(Status.IO, "renameDocument failed moving into '$targetName'")
            invalidateDir(sourceParentDocId)
            invalidateDir(targetParentDocId)
            return
        }
        if (!overwrite) throw SatException(Status.EXIST, "File already exists: $targetName")

        val bakName = ".sat-bak-${UUID.randomUUID().toString().replace("-", "")}"
        val bakUri = try {
            DocumentsContract.renameDocument(resolver, targetUri, bakName)
        } catch (e: Exception) {
            throw SatException(Status.IO, "Could not stage existing target for atomic replace: ${e.message}")
        } ?: throw SatException(Status.IO, "Storage provider failed moving existing target to backup")

        try {
            val renamed = DocumentsContract.renameDocument(resolver, effectiveSourceUri, targetName)
            if (renamed == null) {
                throw SatException(Status.IO, "renameDocument returned null for '$targetName'")
            }
        } catch (e: Exception) {
            // Roll back backup to original name so user data is never lost
            runCatching { DocumentsContract.renameDocument(resolver, bakUri, targetName) }
            throw SatException(Status.IO, "Atomic replace failed and target was restored: ${e.message}")
        }

        invalidateDir(targetParentDocId)
        // Backup deletion happens AFTER destination is in place
        runCatching { DocumentsContract.deleteDocument(resolver, bakUri) }
            .onFailure { android.util.Log.w(TAG, "Leftover backup '$bakName' could not be deleted immediately") }
    }

    /** Finds a child by name without creating side effects, resolving docId to a URI even after prior renames. */
    private fun resolveTargetChildUri(parentDocId: String, treeUri: Uri, name: String): Uri? {
        val rec = cachedDir(parentDocId, treeUri, forceRefresh = true).byName[name] ?: return null
        return rec.uri
    }

    override fun mkdir(path: String, conflictPolicy: Int): Pair<EntryInfo, String> {
        val segs = PathSanitizer.clientSegments(path)
        if (segs.isEmpty()) throw SatException(Status.EXIST, "Storage root already exists")
        if (segs.size == 1 && !isFullRootGranted()) throw SatException(Status.ACCES, "Create folders inside a granted folder (or enable All files access for full root)")
        val parentSegs = segs.dropLast(1)
        val parent = resolveSegments(parentSegs)
        if (!parent.record.isDir) throw SatException(Status.NOTDIR, "Parent directory does not exist")
        val desired = segs.last()
        val existing = findByNameOrStat(parent.docId, parent.treeUri, desired)

        if (existing != null) {
            if (conflictPolicy == ConflictPolicy.KEEP_BOTH) {
                val name = PathSanitizer.uniqueName(desired) { findByNameOrStat(parent.docId, parent.treeUri, it) != null }
                val (_, actualName) = createChild(parent.record, name, DocumentsContract.Document.MIME_TYPE_DIR, true)
                invalidateDir(parent.docId)
                val p = if (parentSegs.isEmpty()) "/$actualName" else "/${parentSegs.joinToString("/")}/$actualName"
                val info = try { stat(p) } catch (_: Exception) { EntryInfo(actualName, EntryKind.DIR, 0, System.currentTimeMillis(), DEFAULT_DIR_MODE) }
                return Pair(info, p)
            }
            if (conflictPolicy == ConflictPolicy.FAIL) throw SatException(Status.EXIST, "Directory already exists: $path")
            if (existing.isDir) return Pair(existing.toEntryInfo(), PathSanitizer.canonical(path))
            throw SatException(Status.EXIST, "A file with that name exists: $path")
        }
        val (_, actualName) = createChild(parent.record, desired, DocumentsContract.Document.MIME_TYPE_DIR, true)
        invalidateDir(parent.docId)
        val p = if (parentSegs.isEmpty()) "/$actualName" else "/${parentSegs.joinToString("/")}/$actualName"
        val info = try { stat(p) } catch (_: Exception) { EntryInfo(actualName, EntryKind.DIR, 0, System.currentTimeMillis(), DEFAULT_DIR_MODE) }
        return Pair(info, p)
    }

    override fun unlink(path: String) {
        val segs = PathSanitizer.clientSegments(path)
        if (segs.isEmpty()) throw SatException(Status.BUSY, "Cannot unlink storage root")
        if (!isFullRootGranted() && segs.size == 1) throw SatException(Status.BUSY, "Cannot unlink a root share folder itself; remove it from SAT shared folders")
        val r = resolveSegments(segs)
        if (r.record.isDir) throw SatException(Status.ISDIR, "Is a directory (use RMDIR): $path")
        try {
            val ok = DocumentsContract.deleteDocument(resolver, r.uri)
            if (!ok) throw SatException(Status.IO, "Storage provider failed to delete file")
        } catch (e: SatException) {
            throw e
        } catch (e: Exception) {
            throw SatException(Status.IO, "Delete failed: ${e.message}")
        }
        invalidateDir(r.parentDocId)
    }

    override fun rmdir(path: String) {
        val segs = PathSanitizer.clientSegments(path)
        if (segs.isEmpty()) throw SatException(Status.BUSY, "Cannot remove storage root")
        if (!isFullRootGranted() && segs.size == 1) throw SatException(Status.BUSY, "Cannot remove a root share folder itself; remove it from SAT shared folders")
        val r = resolveSegments(segs)
        if (!r.record.isDir) throw SatException(Status.NOTDIR, "Not a directory: $path")
        val childCount = countNonInternalChildren(r.docId, r.treeUri, limit = 1)
        if (childCount > 0) throw SatException(Status.NOTEMPTY, "Directory not empty: $path")
        try {
            val ok = DocumentsContract.deleteDocument(resolver, r.uri)
            if (!ok) throw SatException(Status.IO, "Storage provider failed to delete directory")
        } catch (e: SatException) {
            throw e
        } catch (e: Exception) {
            throw SatException(Status.IO, "RMDIR failed: ${e.message}")
        }
        invalidateDir(r.parentDocId)
    }

    private fun countNonInternalChildren(parentDocId: String, treeUri: Uri, limit: Int): Int {
        val cd = cachedDir(parentDocId, treeUri)
        return if (limit <= 1) cd.sortedVisible.size else cd.sortedVisible.size
    }

    override fun rename(oldPath: String, newPath: String, flags: Int): Pair<EntryInfo, String> {
        if ((flags and RenameFlag.SWAP) != 0) throw SatException(Status.NOTSUP, "Atomic RENAME_SWAP is not supported")
        val oldSegs = PathSanitizer.clientSegments(oldPath)
        val newSegs = PathSanitizer.clientSegments(newPath)
        if (oldSegs.isEmpty() || newSegs.isEmpty()) throw SatException(Status.BUSY, "Cannot rename storage root")
        val canonicalOld = PathSanitizer.canonical(oldPath)
        val canonicalNew = PathSanitizer.canonical(newPath)
        if (canonicalOld == canonicalNew) {
            val info = stat(canonicalOld)
            return Pair(info, canonicalNew)
        }
        if (canonicalNew.startsWith("$canonicalOld/")) {
            throw SatException(Status.INVAL, "Cannot move a directory into itself")
        }
        val src = resolveSegments(oldSegs)
        if (!isFullRootGranted() && (isShareTreeRoot(src.record, oldSegs) || newSegs.size == 1)) {
            throw SatException(Status.BUSY, "Cannot rename or move across root shares; perform rename inside a share folder")
        }
        val newParentSegs = newSegs.dropLast(1)
        val newParent = resolveSegments(newParentSegs)
        if (!newParent.record.isDir) throw SatException(Status.NOTDIR, "Destination parent is not a directory")
        val newName = newSegs.last()
        val oldParentSegs = oldSegs.dropLast(1)
        val sameParent = oldParentSegs == newParentSegs

        val targetExisting = findByNameOrStat(newParent.docId, newParent.treeUri, newName)
        if (targetExisting != null) {
            if ((flags and RenameFlag.NOREPLACE) != 0 || (flags and RenameFlag.OVERWRITE) == 0) {
                throw SatException(Status.EXIST, "Destination already exists: $canonicalNew")
            }
            if (!src.record.isDir && targetExisting.isDir) throw SatException(Status.ISDIR, "Cannot overwrite directory with file")
            if (src.record.isDir && !targetExisting.isDir) throw SatException(Status.NOTDIR, "Cannot overwrite file with directory")
            if (src.record.isDir && targetExisting.isDir && cachedDir(targetExisting.docId, targetExisting.treeUri).sortedVisible.isNotEmpty()) {
                throw SatException(Status.NOTEMPTY, "Target directory is not empty: $canonicalNew")
            }
        }

        val overwrite = (flags and RenameFlag.OVERWRITE) != 0
        if (sameParent) {
            if (targetExisting != null && overwrite) {
                // Backup target, rename source to newName, delete backup (atomic swap helper handles URI rename)
                val bakName = ".sat-bak-${UUID.randomUUID().toString().replace("-", "")}"
                val bakUri = DocumentsContract.renameDocument(resolver, targetExisting.uri, bakName)
                    ?: throw SatException(Status.IO, "Could not stage target for rename overwrite")
                try {
                    val renamed = DocumentsContract.renameDocument(resolver, src.uri, newName)
                    if (renamed == null) throw SatException(Status.IO, "renameDocument returned null")
                } catch (e: Exception) {
                    runCatching { DocumentsContract.renameDocument(resolver, bakUri, targetExisting.name) }
                    throw SatException(Status.IO, "Rename failed; target restored: ${e.message}")
                }
                runCatching { DocumentsContract.deleteDocument(resolver, bakUri) }
            } else {
                val renamed = try {
                    DocumentsContract.renameDocument(resolver, src.uri, newName)
                } catch (e: Exception) {
                    throw SatException(Status.IO, "renameDocument failed: ${e.message}")
                } ?: throw SatException(Status.IO, "renameDocument failed (returned null)")
            }
        } else {
            // Cross-directory move
            if (targetExisting != null && overwrite) {
                // Move target into backup in its own directory first so rollback is possible
                val bakName = ".sat-bak-${UUID.randomUUID().toString().replace("-", "")}"
                val bakUri = DocumentsContract.renameDocument(resolver, targetExisting.uri, bakName)
                    ?: throw SatException(Status.IO, "Could not back up existing destination")
                try {
                    moveAndRename(src.uri, src.parentDocId, newParent.record, src.record.name, newName)
                } catch (e: Exception) {
                    runCatching { DocumentsContract.renameDocument(resolver, bakUri, targetExisting.name) }
                    throw e
                }
                runCatching { DocumentsContract.deleteDocument(resolver, bakUri) }
            } else {
                moveAndRename(src.uri, src.parentDocId, newParent.record, src.record.name, newName)
            }
        }

        invalidatePathCaches(canonicalOld)
        updateOpenHandlePaths(canonicalOld, canonicalNew)
        val finalInfo = try {
            stat(canonicalNew)
        } catch (_: Exception) {
            src.record.copy(name = newName).toEntryInfo()
        }
        return Pair(finalInfo, canonicalNew)
    }

    private fun moveAndRename(sourceUri: Uri, oldParentDocId: String, newParentRec: EntryRecord, oldName: String, newName: String) {
        val sourceDocId = try { DocumentsContract.getDocumentId(sourceUri) } catch (_: Exception) { "" }
        var movedUri: Uri? = null
        if (sourceDocId.isNotEmpty()) {
            movedUri = try {
                DocumentsContract.moveDocument(resolver, sourceUri, documentUri(oldParentDocId, newParentRec.treeUri), newParentRec.uri)
            } catch (e: Exception) {
                android.util.Log.w(TAG, "moveDocument threw, trying copy+delete fallback: ${e.message}")
                null
            }
        }
        if (movedUri != null) {
            if (oldName != newName) {
                DocumentsContract.renameDocument(resolver, movedUri, newName)
                    ?: throw SatException(Status.IO, "Move succeeded but final rename to '$newName' failed")
            }
            invalidateDir(oldParentDocId)
            invalidateDir(newParentRec.docId)
            return
        }
        // Fallback: copy + delete (only for files; directories copy recursively with verification)
        recursiveCopyMove(sourceUri, newParentRec, oldName, newName)
    }

    private fun recursiveCopyMove(sourceUri: Uri, newParentRec: EntryRecord, oldName: String, newName: String) {
        val srcDocId = DocumentsContract.getDocumentId(sourceUri)
        val info = querySingleRecord(srcDocId, sourceUri)
        if (info == null) throw SatException(Status.NOENT, "Source disappeared during move")
        if (!info.isDir) {
            directCopyBetweenUris(sourceUri, newParentRec, newName)
        } else {
            val (dirUri, _) = createChild(newParentRec, newName, DocumentsContract.Document.MIME_TYPE_DIR, true)
            val newDirRec = querySingleRecord(DocumentsContract.getDocumentId(dirUri), dirUri) ?: throw SatException(Status.IO, "Failed creating target dir")
            val children = queryChildMap(srcDocId, currentTreeForDocId(srcDocId)).values.filter { !PathSanitizer.isInternalName(it.name) }
            try {
                for (c in children) {
                    recursiveCopyMove(c.uri, newDirRec, c.name, c.name)
                }
            } catch (e: Exception) {
                throw SatException(Status.IO, "Directory move failed mid-copy (partial data may exist at destination): ${e.message}")
            }
        }
        DocumentsContract.deleteDocument(resolver, sourceUri)
    }

    private fun directCopyBetweenUris(sourceUri: Uri, newParentRec: EntryRecord, newName: String) {
        val (destUri, _) = createChild(newParentRec, newName, mimeForName(newName), false)
        val destPfd = resolver.openFileDescriptor(destUri, "rw") ?: throw SatException(Status.IO, "Could not open destination copy")
        try {
            val copied = copyDocumentToFd(sourceUri, destPfd.fileDescriptor, 0L)
            safeFsync(destPfd.fileDescriptor)
        } finally {
            runCatching { destPfd.close() }
        }
    }

    private fun querySingleRecord(docId: String, uri: Uri): EntryRecord? {
        return try {
            resolver.query(uri, PROJECTION, null, null, null)?.use { c ->
                if (!c.moveToFirst()) return null
                val name = c.getString(c.getColumnIndex(DocumentsContract.Document.COLUMN_DISPLAY_NAME)) ?: return null
                val mime = c.getString(c.getColumnIndex(DocumentsContract.Document.COLUMN_MIME_TYPE))
                val sz = if (c.isNull(c.getColumnIndex(DocumentsContract.Document.COLUMN_SIZE))) 0L else c.getLong(c.getColumnIndex(DocumentsContract.Document.COLUMN_SIZE))
                val mt = if (c.isNull(c.getColumnIndex(DocumentsContract.Document.COLUMN_LAST_MODIFIED))) 0L else c.getLong(c.getColumnIndex(DocumentsContract.Document.COLUMN_LAST_MODIFIED))
                val fl = c.getInt(c.getColumnIndex(DocumentsContract.Document.COLUMN_FLAGS))
                EntryRecord(docId, name, mime == DocumentsContract.Document.MIME_TYPE_DIR, sz, mt, fl, uri, currentTreeForDocId(docId))
            }
        } catch (_: Exception) {
            null
        }
    }

    private fun updateOpenHandlePaths(oldCanonical: String, newCanonical: String) {
        for (h in openHandles.values) {
            synchronized(h.lock) {
                if (h.targetPath == oldCanonical) {
                    h.targetPath = newCanonical
                    h.targetName = PathSanitizer.basename(newCanonical)
                    h.targetParentDocId.let { _ -> }
                } else if (h.targetPath.startsWith("$oldCanonical/")) {
                    val suffix = h.targetPath.removePrefix(oldCanonical)
                    h.targetPath = newCanonical + suffix
                    h.targetName = PathSanitizer.basename(h.targetPath)
                }
            }
        }
    }

    override fun setattr(path: String, mask: Int, size: Long, mtimeMs: Long, mode: Int, handleId: Long): EntryInfo {
        val segs = PathSanitizer.clientSegments(path)
        if (segs.isEmpty()) throw SatException(Status.BUSY, "Cannot change attributes of storage root")
        val h = if (handleId != 0L) openHandles[handleId] else openHandles.values.firstOrNull { it.writable && it.targetPath == PathSanitizer.canonical(path) }
        if (h != null) {
            synchronized(h.lock) {
                if (h.closed) throw SatException(Status.NOENT, "File handle closed")
                if ((mask and SetAttrMask.SIZE) != 0) {
                    if (!h.writable) throw SatException(Status.INVAL, "Read-only handle cannot be truncated")
                    Os.ftruncate(h.fd, size)
                    h.logicalSize = size
                }
                return EntryInfo(PathSanitizer.basename(h.targetPath), EntryKind.FILE, h.logicalSize, System.currentTimeMillis(), DEFAULT_FILE_MODE)
            }
        }
        if ((mask and SetAttrMask.SIZE) != 0) {
            if (size < 0) throw SatException(Status.INVAL, "Negative truncate size")
            val r = resolveSegments(segs)
            if (r.record.isDir) throw SatException(Status.ISDIR, "Cannot truncate a directory")
            resolver.openFileDescriptor(r.uri, "rw")?.use { pfd ->
                try {
                    Os.ftruncate(pfd.fileDescriptor, size)
                    safeFsync(pfd.fileDescriptor)
                } catch (e: ErrnoException) {
                    throw SatException(mapErrno(e.errno), "ftruncate failed: ${e.message}")
                }
            } ?: throw SatException(Status.ACCES, "Could not open file to truncate")
            invalidateDir(r.parentDocId)
        }
        return stat(path)
    }

    override fun access(path: String, mode: Int) {
        val info = stat(path)
        if ((mode and 2) != 0 && !hasStorageAccess()) throw SatException(Status.ACCES, "Storage is not writable")
    }

    override fun statfs(): LongArray {
        // Returns [totalBytes, availBytes, blockSize]
        return try {
            val stat = StatFs("/storage/emulated")
            val total = stat.blockCountLong * stat.blockSizeLong
            val avail = stat.availableBlocksLong * stat.blockSizeLong
            longArrayOf(total, avail, 4096L)
        } catch (_: Exception) {
            val stat = StatFs(android.os.Environment.getDataDirectory().path)
            longArrayOf(stat.blockCountLong * stat.blockSizeLong, stat.availableBlocksLong * stat.blockSizeLong, 4096L)
        }
    }

    override fun sha256(path: String): Pair<Long, ByteArray> {
        val r = resolveSegments(PathSanitizer.clientSegments(path))
        if (r.record.isDir) throw SatException(Status.ISDIR, "Cannot hash a directory")
        val digest = java.security.MessageDigest.getInstance("SHA-256")
        var total = 0L
        resolver.openFileDescriptor(r.uri, "r")?.use { pfd ->
            val buf = ByteArray(1024 * 1024)
            var offset = 0L
            while (true) {
                val n = try {
                    Os.pread(pfd.fileDescriptor, buf, 0, buf.size, offset)
                } catch (e: ErrnoException) {
                    throw SatException(Status.IO, "Hash read failed: ${e.message}")
                }
                if (n <= 0) break
                digest.update(buf, 0, n)
                offset += n
                total += n
            }
        } ?: throw SatException(Status.IO, "Could not open file for hashing")
        return Pair(total, digest.digest())
    }

    private fun safeFsync(fd: java.io.FileDescriptor) {
        try {
            Os.fsync(fd)
        } catch (e: ErrnoException) {
            // ENOSPC and EIO must propagate (real data-safety failures). Some FUSE/sdcard layers reject fsync with
            // EINVAL/ENOTSUP; data is already in page cache and atomic rename still protects namespace integrity.
            if (e.errno == OsConstants.ENOSPC) throw e
            if (e.errno == OsConstants.EIO) throw e
            android.util.Log.w(TAG, "fsync returned non-fatal errno ${e.errno} (${e.message})")
        }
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

    // -------------------------------------------------------------------------
    // Resumable verified transfers (XFER_*)
    // -------------------------------------------------------------------------

    private data class XferSidecar(
        val key: String,
        val destPath: String,
        val actualDestPath: String,
        val totalSize: Long,
        val sha256Hex: String,
        val policy: Int,
        val parentDocId: String,
        val partDocId: String,
        val partName: String,
        val treeUriStr: String
    ) {
        fun toJson(): String = JSONObject()
            .put("key", key)
            .put("destPath", destPath)
            .put("actualDestPath", actualDestPath)
            .put("totalSize", totalSize)
            .put("sha256Hex", sha256Hex)
            .put("policy", policy)
            .put("parentDocId", parentDocId)
            .put("partDocId", partDocId)
            .put("partName", partName)
            .put("treeUri", treeUriStr)
            .toString()

        companion object {
            fun fromJson(s: String, defaultTree: String): XferSidecar {
                val o = JSONObject(s)
                return XferSidecar(
                    key = o.getString("key"),
                    destPath = o.getString("destPath"),
                    actualDestPath = o.getString("actualDestPath"),
                    totalSize = o.getLong("totalSize"),
                    sha256Hex = o.optString("sha256Hex", ""),
                    policy = o.optInt("policy", ConflictPolicy.REPLACE),
                    parentDocId = o.getString("parentDocId"),
                    partDocId = o.getString("partDocId"),
                    partName = o.getString("partName"),
                    treeUriStr = o.optString("treeUri", defaultTree)
                )
            }
        }
    }

    private class XferHandle(
        val sidecar: XferSidecar,
        val pfd: ParcelFileDescriptor,
        @Volatile var currentOffset: Long,
        @Volatile var lastFlushedOffset: Long = currentOffset,
        @Volatile var lastUsedMs: Long = System.currentTimeMillis(),
        @Volatile var closed: Boolean = false
    ) {
        val lock = Any()
        val fd get() = pfd.fileDescriptor
    }

    private fun xferDir(): File = File(appContext.filesDir, "xfers").apply { mkdirs() }
    private fun sidecarFile(key: String) = File(xferDir(), "$key.json")

    private fun writeSidecar(sc: XferSidecar) {
        val f = sidecarFile(sc.key)
        val tmp = File(xferDir(), "${sc.key}.json.tmp")
        tmp.writeText(sc.toJson(), Charsets.UTF_8)
        if (!tmp.renameTo(f)) {
            f.writeText(sc.toJson(), Charsets.UTF_8)
            tmp.delete()
        }
    }

    private fun readSidecar(key: String): XferSidecar? {
        if (!key.matches(Regex("[0-9a-f]{24}"))) return null
        val f = sidecarFile(key)
        if (!f.exists()) return null
        return try { XferSidecar.fromJson(f.readText(Charsets.UTF_8), treeUriString() ?: "") } catch (_: Exception) { null }
    }

    private fun deleteSidecar(key: String) {
        sidecarFile(key).delete()
    }

    private fun xferKey(destCanonical: String, totalSize: Long): String {
        val input = CryptoBox.concat(destCanonical.toByteArray(Charsets.UTF_8), "|".toByteArray(Charsets.UTF_8), totalSize.toString().toByteArray(Charsets.UTF_8))
        return CryptoBox.sha256Hex(input).take(24)
    }

    private class StartResult(
        val resumeOffset: Long,
        val token: String,
        val actualDestPath: String,
        val skipped: Boolean
    )

    override fun xferStart(destPath: String, totalSize: Long, expectedSha256Hex: String, policy: Int): Quartet<Long, String, String, Boolean> {
        if (totalSize < 0) throw SatException(Status.INVAL, "Negative totalSize")
        val segs = PathSanitizer.clientSegments(destPath)
        if (segs.isEmpty()) throw SatException(Status.INVAL, "Destination cannot be root")
        val canonicalDest = PathSanitizer.canonical(destPath)
        val key = xferKey(canonicalDest, totalSize)

        synchronized(xferHandles) {
            val existingHandle = xferHandles.remove(key)
            if (existingHandle != null) runCatching { existingHandle.pfd.close() }

            val sidecar = readSidecar(key)
            if (sidecar != null && sidecar.destPath == canonicalDest && sidecar.totalSize == totalSize && sidecar.sha256Hex == expectedSha256Hex) {
                val partUri = documentUri(sidecar.partDocId, Uri.parse(sidecar.treeUriStr.ifEmpty { treeUriString() ?: "" }))
                try {
                    resolver.openFileDescriptor(partUri, "rw")?.use { pfd ->
                        val actualSize = Os.fstat(pfd.fileDescriptor).st_size
                        val resume = minOf(actualSize, totalSize).coerceAtLeast(0L)
                        Os.ftruncate(pfd.fileDescriptor, resume)
                        writeSidecar(sidecar)
                        return Quartet(resume, key, sidecar.actualDestPath, false)
                    }
                } catch (_: Exception) {
                    // Part file vanished or unreadable — fall through to fresh start
                }
            }

            val parentSegs = segs.dropLast(1)
            val parent = resolveSegments(parentSegs)
            if (!parent.record.isDir) throw SatException(Status.NOTDIR, "Destination parent directory does not exist")

            var actualDest = canonicalDest
            val existingTarget = findByNameOrStat(parent.docId, parent.treeUri, segs.last())
            if (existingTarget != null) {
                when (policy) {
                    ConflictPolicy.SKIP -> return Quartet(0L, key, canonicalDest, true)
                    ConflictPolicy.KEEP_BOTH -> {
                        val chosen = PathSanitizer.uniqueName(segs.last()) { findByNameOrStat(parent.docId, parent.treeUri, it) != null }
                        actualDest = if (parentSegs.isEmpty()) "/$chosen" else "/${parentSegs.joinToString("/")}/$chosen"
                    }
                    else -> { /* REPLACE or FAIL handled on commit */ }
                }
            }

            val partNameDesired = ".sat-xfer-$key.part"
            // Remove stale part with same key if it existed without a valid sidecar
            findByNameOrStat(parent.docId, parent.treeUri, partNameDesired)?.let { old ->
                runCatching { DocumentsContract.deleteDocument(resolver, old.uri) }
            }
            invalidateDir(parent.docId)
            val (partUri, partActualName) = createChild(parent.record, partNameDesired, "application/octet-stream", false)
            val partDocId = try { DocumentsContract.getDocumentId(partUri) } catch (_: Exception) { partActualName }

            val sc = XferSidecar(
                key = key,
                destPath = canonicalDest,
                actualDestPath = actualDest,
                totalSize = totalSize,
                sha256Hex = expectedSha256Hex,
                policy = policy,
                parentDocId = parent.docId,
                partDocId = partDocId,
                partName = partActualName,
                treeUriStr = parent.treeUri.toString()
            )
            writeSidecar(sc)
            return Quartet(0L, key, actualDest, false)
        }
    }

    private fun openXferHandle(token: String): XferHandle {
        xferHandles[token]?.let { xh ->
            synchronized(xh.lock) {
                if (!xh.closed) { xh.lastUsedMs = System.currentTimeMillis(); return xh }
            }
        }
        val sc = readSidecar(token) ?: throw SatException(Status.NOENT, "Unknown transfer token (start or resume via XFER_START first)")
        val partUri = documentUri(sc.partDocId, Uri.parse(sc.treeUriStr.ifEmpty { treeUriString() ?: "" }))
        val pfd = resolver.openFileDescriptor(partUri, "rw") ?: throw SatException(Status.NOENT, "Partial upload file missing")
        val size = try { Os.fstat(pfd.fileDescriptor).st_size } catch (_: Exception) { 0L }
        val xh = XferHandle(sc, pfd, size)
        xferHandles[token] = xh
        return xh
    }

    override fun xferWrite(token: String, offset: Long, data: ByteArray): Long {
        if (offset < 0) throw SatException(Status.INVAL, "Negative offset")
        val xh = openXferHandle(token)
        synchronized(xh.lock) {
            if (xh.closed) throw SatException(Status.DISCONNECTED, "Transfer handle closed — retry XFER_START to resume")
            xh.lastUsedMs = System.currentTimeMillis()
            if (offset > xh.currentOffset) {
                throw SatException(Status.INVAL, "Out-of-order chunk creates unwritten gap at offset $offset (expected <= ${xh.currentOffset})")
            }
            var wOff = 0
            try {
                while (wOff < data.size) {
                    val n = Os.pwrite(xh.fd, data, wOff, data.size - wOff, offset + wOff)
                    if (n <= 0) throw SatException(Status.IO, "Short pwrite in transfer")
                    wOff += n
                }
            } catch (e: ErrnoException) {
                throw SatException(mapErrno(e.errno), "Transfer write failed: ${e.message}")
            }
            xh.currentOffset = maxOf(xh.currentOffset, offset + data.size)
            recordTransferDelta("x$token", xh.sidecar.destPath, "upload", xh.sidecar.totalSize, data.size.toLong())
            if (xh.currentOffset - xh.lastFlushedOffset >= 8L * 1024 * 1024) {
                // Periodic durability checkpoint for long-running transfers
                safeFsync(xh.fd)
                xh.lastFlushedOffset = xh.currentOffset
            }
            return xh.currentOffset
        }
    }

    override fun xferCommit(token: String): Pair<EntryInfo, String> {
        val xh = openXferHandle(token)
        val sc: XferSidecar
        synchronized(xh.lock) {
            sc = xh.sidecar
            xh.lastUsedMs = System.currentTimeMillis()
            if (!xh.closed) {
                try {
                    Os.ftruncate(xh.fd, minOf(xh.currentOffset, sc.totalSize))
                    safeFsync(xh.fd)
                } catch (e: ErrnoException) {
                    throw SatException(mapErrno(e.errno), "Final flush failed: ${e.message}")
                } finally {
                    runCatching { xh.pfd.close() }
                    xh.closed = true
                }
            }
            xferHandles.remove(token)
            finishTransfer("x$token")
        }

        val partUri = documentUri(sc.partDocId, Uri.parse(sc.treeUriStr.ifEmpty { treeUriString() ?: "" }))
        val actualSize = try {
            resolver.openFileDescriptor(partUri, "r")?.use { Os.fstat(it.fileDescriptor).st_size } ?: -1L
        } catch (_: Exception) { -1L }
        if (actualSize != sc.totalSize) {
            throw SatException(Status.IO, "Incomplete upload: partial file is $actualSize bytes, expected ${sc.totalSize} bytes")
        }

        if (sc.sha256Hex.isNotEmpty()) {
            val (sizeHashed, digest) = sha256ByUri(partUri)
            val digestHex = CryptoBox.bytesToHex(digest)
            if (sizeHashed != sc.totalSize || !digestHex.equals(sc.sha256Hex, ignoreCase = true)) {
                throw SatException(Status.IO, "SHA-256 verification failed for uploaded file (expected ${sc.sha256Hex}, got $digestHex). Destination was not modified.")
            }
        }

        val finalParentSegs = PathSanitizer.segments(sc.actualDestPath).dropLast(1)
        val finalParentDocId = try { resolveSegments(finalParentSegs).docId } catch (_: Exception) { sc.parentDocId }
        atomicRenameIntoPlace(partUri, sc.parentDocId, finalParentDocId, PathSanitizer.basename(sc.actualDestPath), overwrite = sc.policy != ConflictPolicy.FAIL, treeUri = Uri.parse(sc.treeUriStr.ifEmpty { treeUriString() ?: "" }))
        invalidatePathCaches(sc.actualDestPath)
        deleteSidecar(sc.key)
        val finalInfo = stat(sc.actualDestPath)
        return Pair(finalInfo, sc.actualDestPath)
    }

    private fun sha256ByUri(uri: Uri): Pair<Long, ByteArray> {
        val digest = java.security.MessageDigest.getInstance("SHA-256")
        var total = 0L
        resolver.openFileDescriptor(uri, "r")?.use { pfd ->
            val buf = ByteArray(1024 * 1024)
            var off = 0L
            while (true) {
                val n = try { Os.pread(pfd.fileDescriptor, buf, 0, buf.size, off) } catch (e: ErrnoException) {
                    throw SatException(Status.IO, "Hash read failed: ${e.message}")
                }
                if (n <= 0) break
                digest.update(buf, 0, n)
                off += n
                total += n
            }
        } ?: throw SatException(Status.IO, "Could not open partial file for SHA-256")
        return Pair(total, digest.digest())
    }

    override fun xferAbort(token: String) {
        synchronized(xferHandles) {
            xferHandles.remove(token)?.let { xh ->
                runCatching { xh.pfd.close() }
                runCatching { DocumentsContract.deleteDocument(resolver, documentUri(xh.sidecar.partDocId)) }
            }
            val sc = readSidecar(token)
            if (sc != null) {
                runCatching { DocumentsContract.deleteDocument(resolver, documentUri(sc.partDocId, Uri.parse(sc.treeUriStr.ifEmpty { treeUriString() ?: "" }))) }
                deleteSidecar(token)
            }
        }
    }

    override fun xferQuery(destPath: String, totalSize: Long, expectedSha256Hex: String): Triple<Long, String, Boolean> {
        val canonicalDest = PathSanitizer.canonical(destPath)
        val key = xferKey(canonicalDest, totalSize)
        val sc = readSidecar(key) ?: return Triple(0L, key, false)
        if (sc.destPath != canonicalDest || sc.totalSize != totalSize || sc.sha256Hex != expectedSha256Hex) return Triple(0L, key, false)
        return try {
            resolver.openFileDescriptor(documentUri(sc.partDocId, Uri.parse(sc.treeUriStr.ifEmpty { treeUriString() ?: "" })), "r")?.use { pfd ->
                val sz = minOf(Os.fstat(pfd.fileDescriptor).st_size, totalSize)
                Triple(maxOf(0L, sz), key, true)
            } ?: Triple(0L, key, false)
        } catch (_: Exception) {
            Triple(0L, key, false)
        }
    }

    /** On startup, clean up SAT staging files left behind by a crashed previous process (tracked sidecars + handle records). */
    override fun cleanupStaleSidecars() {
        try {
            val now = System.currentTimeMillis()
            for (f in xferDir().listFiles() ?: emptyArray()) {
                if (!f.name.endsWith(".json")) continue
                val key = f.name.removeSuffix(".json")
                val sc = readSidecar(key)
                if (sc == null || now - f.lastModified() > 24 * 3600 * 1000L) {
                    sc?.let { runCatching { DocumentsContract.deleteDocument(resolver, documentUri(it.partDocId)) } }
                    f.delete()
                }
            }
        } catch (_: Throwable) { /* Never fail startup on janitor */ }
    }
}
