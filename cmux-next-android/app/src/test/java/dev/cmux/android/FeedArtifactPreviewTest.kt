package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class FeedArtifactPreviewTest {
    @Test fun onlySafeWebUrlsAreAccepted() {
        assertEquals("https://cmux.com/path", artifactPreviewUrl("https://cmux.com/path"))
        assertEquals("http://localhost:3000", artifactPreviewUrl("http://localhost:3000"))
        assertNull(artifactPreviewUrl("ftp://cmux.com"))
        assertNull(artifactPreviewUrl("https://user:pass@cmux.com"))
        assertNull(artifactPreviewUrl("https://cmux.com/\nnext"))
        assertNull(artifactPreviewUrl("https://"))
        assertNull(artifactPreviewUrl("https:///path"))
        assertNull(artifactPreviewUrl("content://provider/file"))
    }

    @Test fun textReadIsStrictBoundedAndBomAware() {
        assertEquals("hello", artifactPreviewText("\uFEFFhello".byteInputStream(), 8))
        assertEquals("", artifactPreviewText("".byteInputStream(), 1))
        assertEquals("雪", artifactPreviewText("雪".byteInputStream(), 3))
        assertNull(artifactPreviewText("雪".byteInputStream(), 2))
        assertNull(artifactPreviewText("hello".byteInputStream(), 4))
        assertNull(artifactPreviewText(byteArrayOf(0xc3.toByte(), 0x28).inputStream(), 10))
        assertNull(artifactPreviewText("A\u0000B".byteInputStream(), 10))
    }

    @Test fun zoomClampsAndDismissNeedsUnzoomedDownDrag() {
        assertEquals(1f, artifactPreviewScale(1f, 0.25f), 0.001f)
        assertEquals(2.5f, artifactPreviewScale(2f, 1.25f), 0.001f)
        assertEquals(4f, artifactPreviewScale(3f, 3f), 0.001f)
        assertTrue(artifactPreviewDismiss(1.01f, 121f))
        assertFalse(artifactPreviewDismiss(1.02f, 200f))
        assertFalse(artifactPreviewDismiss(1f, 120f))
        assertFalse(artifactPreviewDismiss(1f, -200f))
    }
}
