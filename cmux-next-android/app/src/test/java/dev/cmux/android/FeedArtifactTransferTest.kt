package dev.cmux.android

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.security.MessageDigest
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class FeedArtifactTransferTest {
    private val id = "a97d3540-98c8-4d25-bbb0-e2d41b4f5392"
    private val path = "/tmp/test.txt"
    private val large = ByteArray(450_000) { (it % 253).toByte() }
    private fun sha(bytes: ByteArray) = MessageDigest.getInstance("SHA-256")
        .digest(bytes).joinToString("") { "%02x".format(it) }

    private fun receipt(n: Int) = JSONObject().put("path", path).put("size", n).toString()

    private class Peer(vararg frames: String) {
        val output = ByteArrayOutputStream()
        var closed = false
        private val replies = ArrayDeque(frames.toList())
        val pipe = FeedUploadPipe(
            send = { check(it.size <= 192 * 1024); output.write(it) },
            receive = { replies.removeFirstOrNull()?.toByteArray() },
            close = { closed = true },
        )
    }

    @Test fun plainUsesBoundedWritesAndReadsSplitReceipt() = runBlocking {
        val bytes = large.copyOf(256 * 1024 - 1)
        val result = receipt(bytes.size)
        val peer = Peer(result.take(10), result.drop(10))
        val steps = mutableListOf<Long>()
        val saved = transferToMac(
            "test.txt", sha(bytes), bytes.size.toLong(), bytes::inputStream,
            { sent, total -> assertEquals(bytes.size.toLong(), total); steps.add(sent) }, id,
        ) { service, args ->
            assertEquals("upload", service)
            assertEquals(bytes.size.toString(), args.getString("size"))
            assertFalse(args.has("sha256"))
            peer.pipe
        }
        assertEquals(listOf(0L, 192L * 1024, bytes.size.toLong()), steps)
        assertArrayEquals(bytes, peer.output.toByteArray())
        assertEquals(path, saved)
        assertTrue(peer.closed)
    }

    @Test fun resumesNonSeekableDocumentAtMacOffset() = runBlocking {
        val peer = Peer("""{"offset":92000}""", receipt(large.size))
        val stream = object : ByteArrayInputStream(large) {
            override fun skip(n: Long) = 0L
        }
        val hash = sha(large)
        val result = transferToMac("test.txt", hash, large.size.toLong(), { stream }, { _, _ -> }, id) { service, args ->
            assertEquals("upload-resume", service)
            assertEquals(id, args.getString("id"))
            assertEquals(hash, args.getString("sha256"))
            peer.pipe
        }
        assertEquals(path, result)
        assertArrayEquals(large.copyOfRange(92000, large.size), peer.output.toByteArray())
        assertTrue(peer.closed)
    }

    @Test fun lostReceiptDoesNotSendTwice() = runBlocking {
        val peer = Peer("""{"offset":450000}""", receipt(large.size))
        val saved = transferToMac(
            "test.txt", sha(large), large.size.toLong(), { error("already sent") }, { _, _ -> }, id,
        ) { _, _ -> peer.pipe }
        assertEquals(path, saved)
        assertEquals(0, peer.output.size())
    }

    @Test fun olderMacGetsPlainServiceOnlyAfterRefusingResume() = runBlocking {
        val peer = Peer(receipt(large.size))
        val opened = mutableListOf<String>()
        var refusalClosed = false
        transferToMac("test.txt", sha(large), large.size.toLong(), large::inputStream, { _, _ -> }, id) { service, _ ->
            opened.add(service)
            if (service == "upload-resume") FeedUploadPipe(
                { error("must wait for offset") },
                { throw LinkFailure("unknown_service") },
                { refusalClosed = true },
            ) else peer.pipe
        }
        assertTrue(refusalClosed)
        assertEquals(listOf("upload-resume", "upload"), opened)
        assertArrayEquals(large, peer.output.toByteArray())
    }

    @Test fun refusalAndInvalidOffsetDoNotReadFile() = runBlocking {
        for (frame in listOf("""{"offset":-1}""", """{"offset":450001}""", """{"error":"forbidden"}""")) {
            val peer = Peer(frame)
            var reads = 0
            val failure = runCatching {
                transferToMac(
                    "test.txt", sha(large), large.size.toLong(), { reads++; large.inputStream() }, { _, _ -> }, id,
                ) { _, _ -> peer.pipe }
            }.exceptionOrNull()
            assertTrue(failure is IllegalStateException)
            assertEquals(0, reads)
            assertTrue(peer.closed)
        }
    }

    @Test fun busyIsRetriableAndCancellationClosesChannel() = runBlocking {
        val peer = Peer("""{"error":"busy"}""")
        val failure = runCatching {
            transferToMac("test.txt", sha(large), large.size.toLong(), large::inputStream, { _, _ -> }, id) { _, _ ->
                peer.pipe
            }
        }.exceptionOrNull()
        assertTrue(failure is IOException)
        assertTrue(peer.closed)
        val cancelled = Peer("""{"offset":0}""")
        val result = runCatching {
            transferToMac("test.txt", sha(large), large.size.toLong(), large::inputStream,
                { sent, _ -> if (sent > 0) throw CancellationException() }, id) { _, _ -> cancelled.pipe }
        }
        assertTrue(result.exceptionOrNull() is CancellationException)
        assertTrue(cancelled.closed)
        assertEquals(192 * 1024, cancelled.output.size())
    }

    @Test fun hashMismatchRetriesOnceFromTheNewOffset() = runBlocking {
        val first = Peer("""{"offset":450000}""", """{"error":"hash_mismatch"}""")
        val second = Peer("""{"offset":0}""", receipt(large.size))
        val peers = ArrayDeque(listOf(first, second))
        val result = transferToMac("test.txt", sha(large), large.size.toLong(), large::inputStream,
            { _, _ -> }, id) { _, args ->
            assertEquals(id, args.getString("id"))
            peers.removeFirst().pipe
        }
        assertEquals(path, result)
        assertArrayEquals(large, second.output.toByteArray())
        assertTrue(first.closed && second.closed)
    }

    @Test fun changedSmallFileAndInvalidReceiptAreNotSuccess() = runBlocking {
        val bytes = "ok".toByteArray()
        for (peer in listOf(Peer("""{"path":"relative","size":2}"""), Peer(receipt(3)), Peer())) {
            val result = runCatching {
                transferToMac("test.txt", sha(bytes), 2L, bytes::inputStream, { _, _ -> }, id) { _, _ -> peer.pipe }
            }
            assertTrue(result.isFailure)
            assertTrue(peer.closed)
        }
        val peer = Peer(receipt(2))
        val changed = runCatching {
            transferToMac("test.txt", sha(bytes), 2L, { "no".byteInputStream() }, { _, _ -> }, id) { _, _ -> peer.pipe }
        }
        assertTrue(changed.isFailure)
        assertEquals(0, peer.output.size())
    }
}
