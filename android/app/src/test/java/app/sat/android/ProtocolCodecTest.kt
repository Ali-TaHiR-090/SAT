package app.sat.android

import app.sat.android.protocol.ByteReader
import app.sat.android.protocol.ByteWriter
import app.sat.android.protocol.EntryInfo
import app.sat.android.protocol.EntryKind
import app.sat.android.protocol.Frame
import app.sat.android.protocol.Op
import app.sat.android.protocol.Protocol
import app.sat.android.protocol.SatException
import app.sat.android.protocol.Status
import org.junit.Assert.*
import org.junit.Test
import java.io.ByteArrayInputStream

class ProtocolCodecTest {

    @Test
    fun primitiveRoundTrip() {
        val w = ByteWriter(8)
        w.u8(255)
        w.u16(65535)
        w.u32(0xFFFFFFFFL)
        w.u64(Long.MAX_VALUE)
        w.i64(-1L)
        w.bool(true)
        w.bool(false)
        w.string("Samsung Galaxy ÄÖÜ — 中文 123")
        w.bytes(byteArrayOf(1, 2, 3, -1))

        val r = ByteReader(w.toByteArray())
        assertEquals(255, r.u8())
        assertEquals(65535, r.u16())
        assertEquals(0xFFFFFFFFL, r.u32())
        assertEquals(Long.MAX_VALUE, r.u64())
        assertEquals(-1L, r.i64())
        assertTrue(r.bool())
        assertFalse(r.bool())
        assertEquals("Samsung Galaxy ÄÖÜ — 中文 123", r.string())
        assertArrayEquals(byteArrayOf(1, 2, 3, -1), r.bytes())
        assertEquals(0, r.remaining)
    }

    @Test
    fun frameRoundTripPreservesOpcodeRequestIdAndBytes() {
        val payload = ByteArray(100_000) { (it % 251).toByte() }
        val original = Frame(Op.WRITE, 4242, payload)
        val decoded = Frame.readFrom(ByteArrayInputStream(original.encode()))
        assertEquals(Op.WRITE, decoded.opcode)
        assertEquals(4242, decoded.requestId)
        assertFalse(decoded.isResponse)
        assertArrayEquals(payload, decoded.payload)
    }

    @Test
    fun responseOpcodeFlagSetCorrectly() {
        val bytes = Frame.response(Frame(Op.STAT, 99, ByteArray(0))) { }.let { Frame.readFrom(ByteArrayInputStream(it)) }
        assertTrue(bytes.isResponse)
        assertEquals(Op.STAT, bytes.baseOpcode)
        assertEquals(Status.OK.toLong(), ByteReader(bytes.payload).u32())
    }

    @Test(expected = SatException::class)
    fun rejectsOversizedDeclaredPayload() {
        val header = ByteWriter()
            .u32(Protocol.MAGIC.toLong())
            .u16(Protocol.VERSION)
            .u16(Op.STAT)
            .i32(1)
            .i32(0)
            .u64(50L * 1024 * 1024) // 50 MiB > 8 MiB cap
            .toByteArray()
        Frame.readFrom(ByteArrayInputStream(header))
    }

    @Test(expected = SatException::class)
    fun rejectsTruncatedPayloadReads() {
        val r = ByteReader(byteArrayOf(1, 2, 3))
        r.u64()
    }

    @Test
    fun entryInfoRoundTrip() {
        val e = EntryInfo("IMG_2026.jpg", EntryKind.FILE, 5_123_456_789L, 1_735_200_000_000L, 0x81A4)
        val w = ByteWriter()
        e.writeTo(w)
        val r = EntryInfo.readFrom(ByteReader(w.toByteArray()))
        assertEquals(e, r)
    }
}
