package dev.cmux.android

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.media.MediaMetadataRetriever
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import java.io.IOException
import java.util.UUID
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class FeedDemoMediaDeviceTest {
    private fun preview(block: (Context, File) -> Unit) {
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val folder = File(context.cacheDir, "previews/${UUID.randomUUID()}")
        check(folder.mkdirs())
        try { block(context, folder) } finally { folder.deleteRecursively() }
    }

    @Test fun reportOpensWithAPaintedTitleAndResults() = preview { context, folder ->
        val item = FeedArtifact("cmux-next-ios/verify/transport-report.pdf", FeedArtifactKind.Pdf)
        val report = materializeDemoArtifact(context, folder, item)
        assertEquals("application/pdf", report.mime)
        val descriptor = requireNotNull(context.contentResolver.openFileDescriptor(requireNotNull(report.uri), "r"))
        PdfRenderer(descriptor).use { document ->
            assertEquals(1, document.pageCount)
            document.openPage(0).use { page ->
                assertEquals(612, page.width)
                assertEquals(792, page.height)
                val bitmap = Bitmap.createBitmap(page.width, page.height, Bitmap.Config.ARGB_8888)
                try {
                    bitmap.eraseColor(Color.WHITE)
                    page.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                    fun ink(ys: IntRange) = ys.any { y -> (48..500).any { x -> Color.red(bitmap.getPixel(x, y)) < 100 } }
                    assertTrue(ink(56..90))
                    assertTrue(ink(145..210))
                } finally { bitmap.recycle() }
            }
        }
    }

    @Test fun terminalMovieOpensThroughTheFileProvider() = preview { context, folder ->
        val item = feedArtifactTerminalSamples.single { it.kind == FeedArtifactKind.Video }
        val movie = materializeDemoArtifact(context, folder, item)
        val player = MediaMetadataRetriever()
        try {
            player.setDataSource(context, requireNotNull(movie.uri))
            assertEquals("360", player.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH))
            assertEquals("240", player.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT))
            val duration = requireNotNull(player.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)).toLong()
            assertTrue(duration in 2990L..3010L)
            requireNotNull(player.getFrameAtTime(1_500_000)).recycle()
        } finally { player.release() }
    }

    @Test fun unrecognizedFilesCannotSelectARealDevicePath() = preview { context, folder ->
        val input = FeedArtifact("../../private/local.pdf", FeedArtifactKind.Pdf)
        try {
            materializeDemoArtifact(context, folder, input)
            fail("Unrecognized demo path resolved")
        } catch (_: IOException) {
            assertTrue(folder.listFiles().orEmpty().isEmpty())
        }
    }
}
