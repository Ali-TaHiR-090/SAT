package app.sat.android.protocol

import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.nio.charset.StandardCharsets

object Protocol {
    const val MAGIC: Int = 0x53415431
    const val VERSION: Int = 1
    const val HEADER_SIZE: Int = 24
    const val MAX_PAYLOAD: Int = 8 * 1024 * 1024
    const val RESPONSE_FLAG: Int = 0x8000
    const val SERVICE_TYPE: String = "_sat._tcp."
}

object Op {
    const val AUTH_BEGIN = 0x0001
    const val AUTH_FINISH = 0x0002
    const val UNPAIR = 0x0003
    const val PING = 0x0004
    const val HELLO = 0x0005

    const val PAIR_START = 0x0010
    const val PAIR_DECISION = 0x0011

    const val STATFS = 0x0100
    const val STAT = 0x0101
    const val READDIR = 0x0102
    const val OPEN = 0x0103
    const val READ = 0x0104
    const val WRITE = 0x0105
    const val FLUSH = 0x0106
    const val RELEASE = 0x0107
    const val CREATE = 0x0108
    const val UNLINK = 0x0109
    const val MKDIR = 0x010A
    const val RMDIR = 0x010B
    const val RENAME = 0x010C
    const val SETATTR = 0x010D
    const val HASH = 0x010E
    const val ACCESS = 0x010F

    const val XFER_START = 0x0200
    const val XFER_WRITE = 0x0201
    const val XFER_COMMIT = 0x0202
    const val XFER_ABORT = 0x0203
    const val XFER_QUERY = 0x0204
}

object Status {
    const val OK = 0
    const val NOENT = 1
    const val EXIST = 2
    const val NOTDIR = 3
    const val ISDIR = 4
    const val NOTEMPTY = 5
    const val ACCES = 6
    const val INVAL = 7
    const val NOSPC = 8
    const val EXDEV = 9
    const val NOTSUP = 10
    const val IO = 11
    const val DISCONNECTED = 12
    const val TIMEDOUT = 13
    const val AUTH = 14
    const val CONFLICT = 15
    const val CANCELED = 16
    const val BUSY = 17
    const val FBIG = 18
    const val NAMETOOLONG = 19
    const val PAIRING_DISABLED = 20
}

object OpenFlag {
    const val WRITE = 1
    const val TRUNCATE = 2
    const val CREATE = 4
    const val EXCLUSIVE = 8
    const val APPEND = 16
}

object ConflictPolicy {
    const val FAIL = 0
    const val REPLACE = 1
    const val SKIP = 2
    const val KEEP_BOTH = 3
}

object RenameFlag {
    const val OVERWRITE = 1
    const val NOREPLACE = 2
    const val SWAP = 4
}

object SetAttrMask {
    const val SIZE = 1
    const val MTIME = 2
    const val ATIME = 4
    const val MODE = 8
    const val UIDGID = 16
}

object EntryKind {
    const val FILE = 1
    const val DIR = 2
}

const val DEFAULT_FILE_MODE: Int = 0x81A4 // 0o100644 (S_IFREG | 0644)
const val DEFAULT_DIR_MODE: Int = 0x41ED  // 0o40755 (S_IFDIR | 0755)

class SatException(val code: Int, override val message: String) : Exception("[$code] $message")

class ByteWriter(initialCapacity: Int = 256) {
    private var buf: ByteArray = ByteArray(initialCapacity.coerceAtLeast(32))
    var size: Int = 0
        private set

    private fun ensure(extra: Int) {
        if (size + extra > buf.size) {
            var next = buf.size * 2
            while (next < size + extra) next *= 2
            buf = buf.copyOf(next)
        }
    }

    fun u8(v: Int): ByteWriter {
        ensure(1)
        buf[size++] = (v and 0xFF).toByte()
        return this
    }

    fun bool(v: Boolean): ByteWriter = u8(if (v) 1 else 0)

    fun u16(v: Int): ByteWriter {
        ensure(2)
        buf[size++] = ((v ushr 8) and 0xFF).toByte()
        buf[size++] = (v and 0xFF).toByte()
        return this
    }

    fun u32(v: Long): ByteWriter {
        ensure(4)
        buf[size++] = ((v ushr 24) and 0xFF).toByte()
        buf[size++] = ((v ushr 16) and 0xFF).toByte()
        buf[size++] = ((v ushr 8) and 0xFF).toByte()
        buf[size++] = (v and 0xFF).toByte()
        return this
    }

    fun i32(v: Int): ByteWriter = u32(v.toLong() and 0xFFFFFFFFL)

    fun u64(v: Long): ByteWriter {
        ensure(8)
        for (i in 7 downTo 0) {
            buf[size++] = ((v ushr (i * 8)) and 0xFF).toByte()
        }
        return this
    }

    fun i64(v: Long): ByteWriter = u64(v)

    fun raw(b: ByteArray, offset: Int = 0, length: Int = b.size): ByteWriter {
        require(offset >= 0 && length >= 0 && offset + length <= b.size) { "Invalid raw slice" }
        ensure(length)
        System.arraycopy(b, offset, buf, size, length)
        size += length
        return this
    }

    fun string(s: String): ByteWriter {
        val bytes = s.toByteArray(StandardCharsets.UTF_8)
        require(bytes.size <= 1024 * 1024) { "String too long for protocol field" }
        u32(bytes.size.toLong())
        return raw(bytes)
    }

    fun bytes(b: ByteArray): ByteWriter {
        u32(b.size.toLong())
        return raw(b)
    }

    fun toByteArray(): ByteArray = buf.copyOf(size)
}

class ByteReader(private val data: ByteArray, private var pos: Int = 0) {
    val remaining: Int get() = data.size - pos

    private fun need(n: Int) {
        if (n < 0 || remaining < n) {
            throw SatException(Status.INVAL, "Truncated protocol payload (needed $n, remaining $remaining)")
        }
    }

    fun u8(): Int {
        need(1)
        return data[pos++].toInt() and 0xFF
    }

    fun bool(): Boolean = u8() != 0

    fun u16(): Int {
        need(2)
        val v = ((data[pos].toInt() and 0xFF) shl 8) or (data[pos + 1].toInt() and 0xFF)
        pos += 2
        return v
    }

    fun u32(): Long {
        need(4)
        val v = ((data[pos].toLong() and 0xFF) shl 24) or
            ((data[pos + 1].toLong() and 0xFF) shl 16) or
            ((data[pos + 2].toLong() and 0xFF) shl 8) or
            (data[pos + 3].toLong() and 0xFF)
        pos += 4
        return v
    }

    fun i32(): Int = u32().toInt()

    fun u64(): Long {
        need(8)
        var v = 0L
        for (i in 0 until 8) {
            v = (v shl 8) or (data[pos++].toLong() and 0xFF)
        }
        return v
    }

    fun i64(): Long = u64()

    fun raw(n: Int): ByteArray {
        need(n)
        val out = data.copyOfRange(pos, pos + n)
        pos += n
        return out
    }

    fun rawInto(dest: ByteArray, destOffset: Int, n: Int): Int {
        if (n <= 0) return 0
        need(n)
        System.arraycopy(data, pos, dest, destOffset, n)
        pos += n
        return n
    }

    fun string(): String {
        val len = u32()
        if (len > 1024 * 1024 || len > remaining) {
            throw SatException(Status.INVAL, "Invalid string length $len")
        }
        val bytes = raw(len.toInt())
        return String(bytes, StandardCharsets.UTF_8)
    }

    fun bytes(maxLen: Int = 8 * 1024 * 1024): ByteArray {
        val len = u32()
        if (len > maxLen || len > remaining) {
            throw SatException(Status.INVAL, "Invalid byte blob length $len")
        }
        return raw(len.toInt())
    }

    fun skipRemaining() {
        pos = data.size
    }
}

data class EntryInfo(
    val name: String,
    val kind: Int,
    val size: Long,
    val mtimeMs: Long,
    val mode: Int
) {
    val isDir: Boolean get() = kind == EntryKind.DIR

    fun writeTo(w: ByteWriter) {
        w.string(name)
        w.u8(kind)
        w.u64(size)
        w.i64(mtimeMs)
        w.i32(mode)
    }

    companion object {
        fun readFrom(r: ByteReader): EntryInfo = EntryInfo(
            name = r.string(),
            kind = r.u8(),
            size = r.u64(),
            mtimeMs = r.i64(),
            mode = r.i32()
        )
    }
}

class Frame(val opcode: Int, val requestId: Int, val payload: ByteArray) {
    val isResponse: Boolean get() = (opcode and Protocol.RESPONSE_FLAG) != 0
    val baseOpcode: Int get() = opcode and 0x7FFF

    fun encode(): ByteArray {
        val out = ByteArray(Protocol.HEADER_SIZE + payload.size)
        val header = ByteWriter(Protocol.HEADER_SIZE)
            .u32(Protocol.MAGIC.toLong())
            .u16(Protocol.VERSION)
            .u16(opcode)
            .i32(requestId)
            .i32(0)
            .u64(payload.size.toLong())
            .toByteArray()
        System.arraycopy(header, 0, out, 0, Protocol.HEADER_SIZE)
        System.arraycopy(payload, 0, out, Protocol.HEADER_SIZE, payload.size)
        return out
    }

    companion object {
        private fun readFully(input: InputStream, buf: ByteArray, off: Int, len: Int) {
            var read = 0
            while (read < len) {
                val n = input.read(buf, off + read, len - read)
                if (n < 0) throw java.io.EOFException("Unexpected EOF on SAT stream")
                read += n
            }
        }

        fun readFrom(input: InputStream): Frame {
            val header = ByteArray(Protocol.HEADER_SIZE)
            readFully(input, header, 0, Protocol.HEADER_SIZE)
            val hr = ByteReader(header)
            val magic = hr.u32()
            if (magic.toInt() != Protocol.MAGIC) {
                throw SatException(Status.INVAL, "Bad frame magic: 0x${magic.toString(16)}")
            }
            val version = hr.u16()
            if (version != Protocol.VERSION) {
                throw SatException(Status.INVAL, "Unsupported protocol version $version")
            }
            val opcode = hr.u16()
            val requestId = hr.i32()
            hr.u32() // reserved flags
            val payloadLen = hr.u64()
            if (payloadLen < 0 || payloadLen > Protocol.MAX_PAYLOAD) {
                throw SatException(Status.INVAL, "Frame payload length out of range: $payloadLen")
            }
            val payload = ByteArray(payloadLen.toInt())
            readFully(input, payload, 0, payload.size)
            return Frame(opcode, requestId, payload)
        }

        fun response(request: Frame, writerBlock: ByteWriter.() -> Unit): ByteArray {
            val w = ByteWriter(512)
            w.u32(Status.OK.toLong()).string("")
            writerBlock(w)
            return Frame(request.opcode or Protocol.RESPONSE_FLAG, request.requestId, w.toByteArray()).encode()
        }

        fun errorResponse(request: Frame, code: Int, message: String, extra: (ByteWriter.() -> Unit)? = null): ByteArray {
            val w = ByteWriter(256)
            w.u32(code.toLong()).string(message.take(512))
            if (extra != null) w.extra()
            return Frame(request.opcode or Protocol.RESPONSE_FLAG, request.requestId, w.toByteArray()).encode()
        }
    }
}

fun ByteReader.readStatusOrThrow(): String {
    val code = u32().toInt()
    val message = string()
    if (code != Status.OK) throw SatException(code, message)
    return message
}
