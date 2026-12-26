package dev.cmux.android

import java.io.File
import java.io.IOException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class FeedArtifactDownloadTest {
    @get:Rule val temporary = TemporaryFolder()
    private val root by lazy { temporary.newFolder("previews") }
    private val path = "/project/notes.txt"
    private val tag = "a".repeat(64)

    private fun destination() = File(temporary.newFolder(), "notes.txt")

    private fun header(size: Long, version: String? = tag) =
        JSONObject().put("size", size).put("tag", version).toString()

    private class Peer(vararg frames: String) {
        private val chunks = ArrayDeque(frames.toList())
        var closed = 0
        val reader = FeedArtifactReader(
            receive = { chunks.removeFirstOrNull()?.toByteArray() },
            close = { closed++ },
        )
    }

    /** Assert the exact number and order of full reads and zero-length validation requests. */
    private suspend fun download(
        target: File,
        vararg exchanges: Pair<Boolean, Peer>,
        owner: String = "owner",
        mac: String = "desktop",
        remote: String = path,
    ): Long {
        val expected = ArrayDeque(exchanges.toList())
        try {
            return downloadFeedArtifact(root, target, owner, mac, remote) { args ->
                assertTrue("unexpected extra request", expected.isNotEmpty())
                val (probe, peer) = expected.removeFirst()
                assertEquals(remote, args.getString("path"))
                if (probe) assertEquals("0", args.get("length")) else assertFalse(args.has("length"))
                peer.reader
            }
        } finally {
            assertTrue("missing request", expected.isEmpty())
            exchanges.forEach { (_, peer) -> assertEquals(1, peer.closed) }
        }
    }

    private suspend fun prime() {
        val first = destination()
        assertEquals(5L, download(first, false to Peer(header(5), "he", "llo")))
        assertEquals("hello", first.readText())
        assertTrue(first.delete())
    }

    @Test fun hotPreviewRevalidatesAndNeedsNoBody() = runBlocking {
        prime()
        val second = destination()
        assertEquals(5L, download(second, true to Peer(header(5))))
        assertEquals("hello", second.readText())
    }

    @Test fun sameLengthEditInvalidatesOldBytesAndRetainsNewCopy() = runBlocking {
        prime()
        val edited = header(5, "b".repeat(64))
        val next = destination()
        download(next, true to Peer(edited), false to Peer(edited, "wo", "rld"))
        assertEquals("world", next.readText())
        val last = destination()
        download(last, true to Peer(edited))
        assertEquals("world", last.readText())
    }

    @Test fun changedSizeWithSameTagDemandsFullRead() = runBlocking {
        prime()
        val next = destination()
        download(next, true to Peer(header(3)), false to Peer(header(3), "new"))
        assertEquals("new", next.readText())
    }

    @Test fun noTagMeansNoRetainedCopyForLegacyHost() = runBlocking {
        repeat(2) { n ->
            val target = destination()
            assertEquals(1L, download(target, false to Peer(header(1, null), n.toString())))
            assertEquals(n.toString(), target.readText())
        }
    }

    @Test fun sameTagNeverSharesContentsAcrossAccountsMacsOrPaths() = runBlocking {
        prime()
        for ((owner, mac, remote) in listOf(
            Triple("other", "desktop", path),
            Triple("owner", "laptop", path),
            Triple("owner", "desktop", "/elsewhere/notes.txt"),
        )) {
            val target = destination()
            download(target, false to Peer(header(5), "other"), owner = owner, mac = mac, remote = remote)
            assertEquals("other", target.readText())
        }
        val original = destination()
        download(original, true to Peer(header(5)))
        assertEquals("hello", original.readText())
    }

    @Test fun unansweredProbeRetriesFullReadAndNeverReturnsStaleBytesOffline() = runBlocking {
        prime()
        val target = destination()
        val result = runCatching { download(target, true to Peer(), false to Peer()) }
        assertTrue(result.isFailure)
        assertFalse(result.exceptionOrNull() is AssertionError)
        assertFalse(target.exists())
    }

    @Test fun missingInvalidAndOverrunFramesDoNotPublishAPartialCopy() = runBlocking {
        for (peer in listOf(
            Peer(), Peer("{"), Peer("{}"), Peer(header(-1)), Peer(header(Long.MAX_VALUE)),
            Peer(header(5), "hi"), Peer(header(2), "abc"), Peer(header(2), "ok", "x"),
        )) {
            val target = destination()
            val result = runCatching { download(target, false to peer) }
            assertTrue(result.isFailure)
            assertFalse(result.exceptionOrNull() is AssertionError)
            assertFalse(target.exists())
        }
        prime()
    }

    @Test fun emptyFileHasAnEmptyTarget() = runBlocking {
        val target = destination()
        assertEquals(0L, download(target, false to Peer(header(0))))
        assertTrue(target.isFile)
        assertEquals(0L, target.length())
    }

    @Test fun cancellationAndTransportFailureCleanUpAndCloseTheChannel() = runBlocking {
        for (error in listOf(CancellationException("cancel"), IOException("offline"))) {
            var calls = 0
            var closed = 0
            val target = destination()
            val result = runCatching {
                downloadFeedArtifact(root, target, "owner", "desktop", path) {
                    FeedArtifactReader(
                        receive = {
                            when (calls++) {
                                0 -> header(6).toByteArray()
                                1 -> "ab".toByteArray()
                                else -> throw error
                            }
                        },
                        close = { closed++ },
                    )
                }
            }
            assertTrue(result.isFailure)
            if (error is CancellationException) assertTrue(result.exceptionOrNull() is CancellationException)
            assertEquals(1, closed)
            assertFalse(target.exists())
        }
    }
}
