package app.sat.android.storage

import app.sat.android.protocol.EntryInfo

data class Quartet<A, B, C, D>(val first: A, val second: B, val third: C, val fourth: D)

data class TransferSnapshot(
    val active: List<SafStorage.ActiveTransfer>,
    val bytesPerSecond: Double,
    val openHandles: Int
)

/** Common interface implemented by both the direct POSIX storage engine (All Files Access) and SAF engine. */
interface StorageBackend {
    fun hasStorageAccess(): Boolean
    fun describeMode(): String

    fun statfs(): LongArray
    fun stat(path: String, clientView: Boolean = true): EntryInfo
    fun readdir(path: String, offsetIndex: Int, maxCount: Int): Triple<List<EntryInfo>, Boolean, Int>
    fun open(path: String, openMode: Int, conflictPolicy: Int, sessionId: String): Pair<Long, Pair<EntryInfo, String>>
    fun read(handleId: Long, offset: Long, length: Int): ByteArray
    fun write(handleId: Long, offset: Long, data: ByteArray): Long
    fun flush(handleId: Long): EntryInfo
    fun release(handleId: Long, commit: Boolean): Pair<EntryInfo, String>
    fun mkdir(path: String, conflictPolicy: Int): Pair<EntryInfo, String>
    fun unlink(path: String)
    fun rmdir(path: String)
    fun rename(oldPath: String, newPath: String, flags: Int): Pair<EntryInfo, String>
    fun setattr(path: String, mask: Int, size: Long, mtimeMs: Long, mode: Int, handleId: Long): EntryInfo
    fun access(path: String, mode: Int)
    fun sha256(path: String): Pair<Long, ByteArray>

    fun xferStart(destPath: String, totalSize: Long, expectedSha256Hex: String, policy: Int): Quartet<Long, String, String, Boolean>
    fun xferWrite(token: String, offset: Long, data: ByteArray): Long
    fun xferCommit(token: String): Pair<EntryInfo, String>
    fun xferAbort(token: String)
    fun xferQuery(destPath: String, totalSize: Long, expectedSha256Hex: String): Triple<Long, String, Boolean>

    fun markSessionDisconnected(sessionId: String)
    fun closeAllHandles()
    fun startJanitor()
    fun cleanupStaleSidecars()
    fun getTransferSnapshot(): Triple<List<SafStorage.ActiveTransfer>, Double, Int>
    fun finishTransfer(handleKey: String)
}
