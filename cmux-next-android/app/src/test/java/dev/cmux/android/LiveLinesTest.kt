package dev.cmux.android

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertThrows
import org.junit.Test

class LiveLinesTest {
    private fun stream(vararg fragments: ByteArray, limit: Int = 1024): LiveLines {
        val frames = fragments.iterator()
        return LiveLines({ if (frames.hasNext()) frames.next() else null }, { error("unexpected write") }, limit)
    }

    @Test fun utf8CanSplitAtEveryByteIncludingTheDelimiter() = runBlocking {
        val message = "café 🚀 東京\nnext"
        val bytes = (JSONObject().put("text", message).toString() + "\n").toByteArray()
        for (split in 0..bytes.size) {
            val reader = stream(
                bytes.copyOfRange(0, split), byteArrayOf(), bytes.copyOfRange(split, bytes.size),
                limit = bytes.size - 1,
            )
            assertEquals(message, reader.recv()!!.getString("text"))
            assertNull(reader.recv())
        }
    }

    @Test fun skipsBlankLinesAndRetainsSubsequentRepliesWithoutAnotherRead() = runBlocking {
        val frame = "\n{\"id\":1}\n\n{\"id\":2}\r\n".toByteArray()
        var reads = 0
        val lines = LiveLines({ if (++reads == 1) frame else null }, {}, limit = 10)
        assertEquals(1, lines.recv()!!.getInt("id"))
        assertEquals(2, lines.recv()!!.getInt("id"))
        assertEquals(1, reads)
        assertNull(lines.recv())
    }

    @Test fun overlongLineFailsWithoutWaitingForDelimiterOrEof() {
        var reads = 0
        val lines = LiveLines({
            when (++reads) {
                1 -> ByteArray(1024 * 1024) { 'a'.code.toByte() }
                2 -> byteArrayOf(42)
                else -> error("read past bound")
            }
        }, {}, limit = 1024 * 1024)
        val failure = assertThrows(LiveError::class.java) { runBlocking { lines.recv() } }
        assertEquals("too_large", failure.code)
        assertEquals(2, reads)
    }

    @Test fun truncatedOrInvalidDataIsRejectedWithoutEchoingInput() {
        for (bytes in listOf(
            "{\"token\":\"private\"}".toByteArray(),
            "{\"token\":\"private".toByteArray() + byteArrayOf(0xc3.toByte()) + "\"}\n".toByteArray(),
            "{\"private\":}\n".toByteArray(),
            "[\"private\"]\n".toByteArray(),
            "{}{\"private\":true}\n".toByteArray(),
            "{} private\n".toByteArray(),
        )) {
            val failure = assertThrows(LiveError::class.java) { runBlocking { stream(bytes).recv() } }
            assertEquals("invalid_reply", failure.code)
            assertFalse(failure.toString().contains("private"))
            assertNull(failure.cause)
        }
    }

    @Test fun writerAppendsOneNewlineAndCountsUtf8BytesBeforeWriting() {
        val packet = JSONObject().put("text", "café\n🚀")
        val encoded = packet.toString().toByteArray()
        val writes = mutableListOf<ByteArray>()
        fun writer(limit: Int) = LiveLines({ null }, { writes.add(it) }, limit)
        runBlocking { writer(encoded.size).send(packet) }
        assertArrayEquals(encoded + byteArrayOf(10), writes.single())
        val failure = assertThrows(LiveError::class.java) {
            runBlocking { writer(encoded.size - 1).send(packet) }
        }
        assertEquals("too_large", failure.code)
        assertEquals(1, writes.size)
    }

    @Test fun writerRejectsRequestsLargerThanHostPolicyEvenWhenReaderCanHandleLargerReplies() {
        val writer = LiveLines({ null }, { error("overlong request reached the channel") })
        val packet = JSONObject().put("text", "x".repeat(4 * 1024 * 1024))
        val failure = assertThrows(LiveError::class.java) { runBlocking { writer.send(packet) } }
        assertEquals("too_large", failure.code)
    }

    @Test fun cancellationIsNotReportedAsAProtocolFailure() {
        val cancelled = CancellationException("stopped")
        val lines = LiveLines({ throw cancelled }, {})
        val failure = assertThrows(CancellationException::class.java) { runBlocking { lines.recv() } }
        assertSame(cancelled, failure)
    }
}
