package app.sat.android.storage

import app.sat.android.protocol.SatException
import app.sat.android.protocol.Status

/**
 * Enforces canonical relative paths within the granted SAF root. Never resolves `..`, never allows NUL
 * or control characters, and shields SAT's internal staging/temporary files from client namespace ops.
 */
object PathSanitizer {
    const val MAX_SEGMENT_BYTES = 255
    const val MAX_PATH_BYTES = 4096
    const val MAX_SEGMENTS = 128

    private val INTERNAL_PREFIXES = listOf(".sat-write-", ".sat-xfer-", ".sat-bak-")

    fun isInternalName(name: String): Boolean = INTERNAL_PREFIXES.any { name.startsWith(it) }

    /**
     * Validates and normalizes a wire path. Root ("/" or "") returns emptyList().
     * Throws SatException with appropriate POSIX-mappable status on invalid input.
     */
    fun segments(path: String): List<String> {
        if (path.isEmpty() || path == "/") return emptyList()
        val rawBytes = path.toByteArray(Charsets.UTF_8)
        if (rawBytes.size > MAX_PATH_BYTES) throw SatException(Status.NAMETOOLONG, "Path exceeds $MAX_PATH_BYTES bytes")
        if (!path.startsWith("/")) throw SatException(Status.INVAL, "Path must be absolute from storage root: $path")
        val parts = path.split("/")
        // parts[0] is "" before the leading slash; parts.last() must not be "" (no trailing slash except root)
        if (parts.size <= 1 || parts.last().isEmpty()) {
            throw SatException(Status.INVAL, "Trailing slash or malformed path: $path")
        }
        val result = ArrayList<String>(parts.size - 1)
        for (i in 1 until parts.size) {
            val seg = parts[i]
            if (seg.isEmpty() || seg == "." || seg == "..") {
                throw SatException(Status.INVAL, "Invalid path segment '$seg'")
            }
            if (seg.toByteArray(Charsets.UTF_8).size > MAX_SEGMENT_BYTES) {
                throw SatException(Status.NAMETOOLONG, "Filename exceeds $MAX_SEGMENT_BYTES bytes")
            }
            for (ch in seg) {
                if (ch.code < 0x20 || ch.code == 0x7F) {
                    throw SatException(Status.INVAL, "Control character in filename")
                }
            }
            result.add(seg)
        }
        if (result.size > MAX_SEGMENTS) throw SatException(Status.NAMETOOLONG, "Path nesting too deep")
        return result
    }

    fun canonical(path: String): String {
        val segs = segments(path)
        return if (segs.isEmpty()) "/" else "/" + segs.joinToString("/")
    }

    /** Validates a path AND ensures no component accesses SAT internal staging names. */
    fun clientSegments(path: String): List<String> {
        val segs = segments(path)
        for (seg in segs) {
            if (isInternalName(seg)) {
                throw SatException(Status.NOENT, "Reserved system file name")
            }
        }
        return segs
    }

    fun validateNewLeafName(name: String) {
        if (name.isEmpty() || name == "." || name == ".." || name.contains('/')) {
            throw SatException(Status.INVAL, "Invalid file name '$name'")
        }
        if (isInternalName(name)) throw SatException(Status.ACCES, "Reserved file name")
        if (name.toByteArray(Charsets.UTF_8).size > MAX_SEGMENT_BYTES) {
            throw SatException(Status.NAMETOOLONG, "Filename exceeds $MAX_SEGMENT_BYTES bytes")
        }
        for (ch in name) {
            if (ch.code < 0x20 || ch.code == 0x7F) throw SatException(Status.INVAL, "Control character in filename")
        }
    }

    fun basename(path: String): String {
        val segs = segments(path)
        return if (segs.isEmpty()) "" else segs.last()
    }

    fun parentPath(path: String): String {
        val segs = segments(path)
        if (segs.isEmpty()) throw SatException(Status.BUSY, "Root has no parent")
        return if (segs.size == 1) "/" else "/" + segs.dropLast(1).joinToString("/")
    }

    fun join(parent: String, name: String): String {
        val p = canonical(parent)
        validateNewLeafName(name)
        return if (p == "/") "/$name" else "$p/$name"
    }

    /** Finds unique `name (1).ext`, `name (2).ext`, ... given an existing-name predicate. */
    fun uniqueName(desired: String, exists: (String) -> Boolean): String {
        if (!exists(desired)) return desired
        val dot = desired.lastIndexOf('.')
        val base = if (dot > 0) desired.substring(0, dot) else desired
        val ext = if (dot > 0) desired.substring(dot) else ""
        for (i in 1..10_000) {
            val candidate = "$base ($i)$ext"
            if (candidate.toByteArray(Charsets.UTF_8).size <= MAX_SEGMENT_BYTES && !exists(candidate)) return candidate
        }
        throw SatException(Status.EXIST, "Could not find a unique filename")
    }
}
