package dev.cmux.android

import android.content.Context
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Typeface
import android.graphics.pdf.PdfDocument
import androidx.core.content.FileProvider
import java.io.File
import java.io.IOException

/** Uses the same page geometry and demonstration data as MockArtifactSource.renderReport. */
internal fun writeDemoTransportReport(file: File) {
    val document = PdfDocument()
    try {
        val page = document.startPage(PdfDocument.PageInfo.Builder(612, 792, 1).create())
        try {
            val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                textSize = 26f
                typeface = Typeface.DEFAULT_BOLD
                color = Color.BLACK
            }
            page.canvas.drawText("Transport switch: test report", 48f, 56f - paint.ascent(), paint)
            paint.typeface = Typeface.DEFAULT
            paint.textSize = 15f
            paint.color = Color.DKGRAY
            listOf(
                "WebRTC and WireGuard dial the same Link.", "",
                "• swift test: 14 passed",
                "• cargo test -p cmux-mobile-link: 31 passed",
                "• Relay fallback: verified on cellular",
            ).forEachIndexed { i, line ->
                page.canvas.drawText(line, 48f, 110f - paint.ascent() + i * paint.fontSpacing, paint)
            }
        } finally {
            document.finishPage(page)
        }
        file.outputStream().use { document.writeTo(it) }
    } finally {
        document.close()
    }
}

internal fun materializeDemoArtifact(context: Context, folder: File, item: FeedArtifact): FeedArtifact {
    // Fixed output names only. Labels in the demo transcript are never disk paths.
    val file = when {
        item.kind == FeedArtifactKind.Pdf && item.name == "transport-report.pdf" ->
            File(folder, "transport-report.pdf").also(::writeDemoTransportReport)
        item.kind == FeedArtifactKind.Video && item.name == "demo.mp4" ->
            File(folder, "demo.mp4").also { output ->
                context.resources.openRawResource(R.raw.transport_demo).use { input ->
                    output.outputStream().use { input.copyTo(it) }
                }
            }
        else -> {
            val sample = (feedArtifactSamples + feedArtifactTerminalSamples + feedArtifactDocs)
                .firstOrNull { it.kind == item.kind && it.name == item.name && it.text != null }
                ?: throw IOException()
            return item.copy(text = sample.text)
        }
    }
    val uri = FileProvider.getUriForFile(context, context.packageName + ".files", file)
    return item.copy(uri = uri, size = file.length(), mime = context.contentResolver.getType(uri))
}
