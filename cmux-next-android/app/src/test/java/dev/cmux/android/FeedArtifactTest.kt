package dev.cmux.android

import java.io.IOException
import java.io.InputStream
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class FeedArtifactTest {
    @Test fun filtersMirrorFileAndMediaChips() {
        assertFalse(FeedArtifactFilter.Files.accepts(FeedArtifactKind.Link))
        assertFalse(FeedArtifactFilter.Files.accepts(FeedArtifactKind.Directory))
        assertTrue(FeedArtifactFilter.Videos.accepts(FeedArtifactKind.Audio))
        assertTrue(FeedArtifactFilter.Documents.accepts(feedArtifactKind("README.MD")))
        assertTrue(FeedArtifactFilter.Images.accepts(feedArtifactKind("untitled", "image/jpeg")))
        assertTrue(FeedArtifactFilter.Code.accepts(feedArtifactKind("src/main.KT")))
        assertEquals(FeedArtifactKind.Binary, feedArtifactKind("capture.unknown"))
    }

    @Test fun pickerNamesCannotEscapeThePreviewFolder() {
        assertEquals("photo.jpg", safeFeedArtifactName("../../photo.jpg"))
        assertEquals("report.txt", safeFeedArtifactName("C:\\temp\\report.txt"))
        assertEquals("Attachment", safeFeedArtifactName(" .. "))
        assertEquals("Attachment", safeFeedArtifactName("/"))
        assertEquals("file.png", safeFeedArtifactName("file\u202e.png"))
    }

    @Test fun terminalReferencesAreScopedAndUrlsAreNeverReadAsFiles() {
        val rows = feedArtifactReferences(
            "\u001b[33msrc/main.rs:42:3\u001b[0m src/main.rs\nhttps://example.org/docs/x.md\n/report.log",
            "/project", "mac-a",
        )
        assertEquals(listOf("/report.log", "https://example.org/docs/x.md", "src/main.rs"), rows.map { it.reference })
        assertEquals("example.org", rows[1].name)
        assertNull(rows[1].pathOnMac)
        assertEquals("/project/src/main.rs", rows.last().pathOnMac)
        assertEquals("mac-a", rows.last().macId)
        assertEquals(42, rows.last().line)
        assertEquals("src/main.rs:42", rows.last().location)
        assertNull(feedArtifactReferences("README.md", null, "mac-b").single().pathOnMac)
    }

    @Test fun listingsAndCompilerReferencesKeepTheMacIdentityAndFirstSpelling() {
        val rows = feedArtifactReferences(
            """
                drwxr-xr-x  4 demo staff 128 Jan 10 10:30 docs
                /private/tmp/build.rs:27:3 /tmp/build.rs:49:2
                src/link/ target/debug/cmux Dockerfile LICENSE ~/notes.md
                10:30 123/321 1.2.3 image.unknown
            """.trimIndent(), "/project", "desktop",
        ).associateBy { it.reference }
        assertEquals(7, rows.size)
        assertEquals(FeedArtifactKind.Directory, rows["docs/"]?.kind)
        assertEquals(FeedArtifactKind.Directory, rows["src/link/"]?.kind)
        assertEquals(FeedArtifactKind.Binary, rows["target/debug/cmux"]?.kind)
        assertEquals(FeedArtifactKind.Text, rows["Dockerfile"]?.kind)
        assertEquals(FeedArtifactKind.Text, rows["LICENSE"]?.kind)
        assertEquals(27, rows["/private/tmp/build.rs"]?.line)
        assertNull(rows["/tmp/build.rs"])
        assertNull(rows.getValue("~/notes.md").pathOnMac)
    }

    @Test fun oldestPathsAreDroppedInBatches() {
        val rows = feedArtifactReferences((1..1001).joinToString("\n") { "path/$it.txt" }, "/tmp", "m")
        assertEquals(875, rows.size)
        assertEquals("1001.txt", rows.first().name)
        assertEquals("127.txt", rows.last().name)
    }

    @Test fun lengthUsesActualBytesAndHashIsStable() = runBlocking {
        val seen = mutableListOf<Long>()
        val hash = feedFingerprint("abc".byteInputStream()) { _, _, total -> seen += total }
        assertEquals(listOf(3L), seen)
        assertEquals(3L, hash.length)
        assertEquals("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", hash.digest)
    }

    @Test fun scopeDoesNotAliasForDifferentOwnersOrMacs() {
        assertNotEquals(feedArtifactOwnerKey("a", "b|c"), feedArtifactOwnerKey("a|b", "c"))
        assertNotEquals(feedArtifactOwnerKey("a", "b"), feedArtifactOwnerKey("a", "c"))
        assertEquals(64, feedArtifactOwnerKey("owner", "mac").length)
    }

    @Test fun incompleteRetainedFilesNeverReplaceTheOriginalStream() {
        val folder = java.nio.file.Files.createTempDirectory("cmux-attachments").toFile()
        try {
            val cached = java.io.File(folder, "digest")
            cached.writeText("one")
            val complete = FeedFingerprint("digest", 3, cached)
            assertEquals("one", complete.open { error("Unexpected fallback") }.bufferedReader().use { it.readText() })
            cached.writeText("xx")
            assertEquals("two", complete.open { "two".byteInputStream() }.bufferedReader().use { it.readText() })
        } finally {
            folder.deleteRecursively()
        }
    }

    @Test fun failedReadsCannotBeCommittedAsCompletedHashes() {
        assertThrows(IOException::class.java) {
            runBlocking {
                feedFingerprint(object : InputStream() {
                    override fun read(): Int = throw IOException()
                })
            }
        }
    }

    @Test fun largeFilesAreAllowedWhenStorageIsAvailable() {
        val size = 4L shl 30
        val reserve = 64L shl 20
        assertFalse(feedArtifactFits(0, 0))
        assertFalse(feedArtifactFits(reserve + size - 1, size))
        assertTrue(feedArtifactFits(reserve + size, size))
        assertFalse(feedArtifactFits(Long.MAX_VALUE, Long.MAX_VALUE))
        assertFalse(feedArtifactFits(Long.MAX_VALUE, -1))
        assertEquals(50, feedArtifactProgress(size / 2, size))
        assertEquals(100, feedArtifactProgress(0, 0))
        assertEquals(100, feedArtifactProgress(101, 100))
        assertNull(feedArtifactProgress(4, null))
    }

    @Test fun automaticRetriesAreBoundedAndJittered() {
        assertEquals(375L, feedRetryDelay(0, 0.0))
        assertEquals(1000L, feedRetryDelay(1, 0.5))
        assertEquals(8000L, feedRetryDelay(17, 0.5))
        assertEquals(10_000L, feedRetryDelay(100, 1.0))
    }

    @Test fun feedRowsAreScopedToSelectedMacAndDeduplicated() {
        val row = AgentRow("r-a", AgentRowKind.RESPONSE, "/tmp/main.kt https://example.com\n/tmp/main.kt")
        val other = AgentRow("r-b", AgentRowKind.RESPONSE, "/tmp/other.kt")
        fun post(id: String, mac: String, value: AgentRow) = FeedPost(
            id, mac, "Workspace", "tab", "Agent", value, 0L, sourceMac = mac,
        )
        val selected = feedArtifactsFromPosts(
            listOf(post("a", "mac-a", row), post("b", "mac-b", other)), "mac-a",
        )
        // The iOS extractor keeps the first occurrence, then ArtifactsBrowser
        // presents references in descending order. A duplicate does not promote a path.
        assertEquals(listOf("https://example.com", "/tmp/main.kt"), selected.map { it.reference })
        assertEquals("/tmp/main.kt", selected.last().pathOnMac)
        assertNull(selected.first().pathOnMac)
        assertTrue(selected.all { it.macId == "mac-a" })
    }

}
