package dev.cmux.android

import org.junit.Assert.*
import org.junit.Test

class ChiefMediaRecordingsTest {
    @Test fun standaloneMovieSpellingsAreDeduplicatedInOrder() {
        val sources = listOf(
            "/tmp/clip.mp4", "file:///tmp/clip.mp4", "file://localhost/tmp/clip.mp4",
            "</tmp/clip.mp4>", "`/tmp/clip.mp4`", "[clip](/tmp/clip.mp4)", "![clip](</tmp/clip.mp4>)",
            "[clip](/Users/me/Demo%20Take%202.MOV)",
            "[clip](/tmp/with-title.mov \"recorded on Mac\")",
            "![clip](</tmp/angle-title.m4v> 'recorded')", "/private/tmp/a/../b.m4v",
        )
        assertEquals(
            listOf("/tmp/clip.mp4", "/Users/me/Demo Take 2.MOV", "/tmp/with-title.mov",
                "/tmp/angle-title.m4v", "/private/tmp/b.m4v"),
            chiefRecordings(sources.joinToString("\n")),
        )
    }

    @Test fun noRelativeExternalPrivateOrNonMoviePaths() {
        val sources = listOf(
            "~/clip.mp4", "file://host/tmp/clip.mp4", "/tmp/clip.webm", "sentence /tmp/movie.mov",
            "https://example.org/tmp/a.mov", "/tmp/../../etc/clip.mp4", "[clip](/tmp/%00.mp4)",
            "/Users/me/.ssh/clip.mp4", "/Users/me/.config/gh/clip.mp4", "/tmp/a/.gnupg/clip.mp4",
            "/Users/me/Library/Keychains/clip.mp4", "/tmp/.env.mp4", "/tmp/.AWS/clip.mp4",
            "[clip](/tmp/x.mov) and [two](/tmp/y.mov)", "/tmp/clip.mp4?token=test",
        )
        assertTrue(chiefRecordings(sources.joinToString("\n")).isEmpty())
    }

    @Test fun decoderIsOnlyOfferedMovieBytes() {
        fun has(kind: String) = chiefMovieBytes(ByteArray(4) + kind.toByteArray())
        assertTrue(has("ftypisom"))
        assertTrue(has("ftypqt  "))
        assertTrue(has("moov"))
        assertTrue(has("wide"))
        assertFalse(has("ftypM4A "))
        assertFalse(has("ftyp"))
        assertFalse(chiefMovieBytes("not a video".toByteArray()))
    }
}
