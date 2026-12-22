package dev.cmux.android

/** Decide once when the second finger lands. A zoomed page owns the entire pinch,
 * even if it returns to minimum scale while both fingers are still down.
 */
internal class BrowserPinch {
    private var start = 0f
    private var decided = false

    fun reset() {
        decided = false
        start = 0f
    }

    fun begin(span: Float, canZoomOut: Boolean) {
        if (decided || canZoomOut || span <= 0f || !span.isFinite()) {
            cancel()
            return
        }
        decided = true
        start = span
    }

    fun cancel() {
        decided = true
        start = 0f
    }

    fun opensOverview(span: Float): Boolean {
        if (start == 0f) return false
        if (span > start * 1.05f || !span.isFinite() || span < 0f) {
            // A pinch that began by zooming the page in also belongs to the page.
            cancel()
            return false
        }
        if (span > start * 0.70f) return false
        cancel()
        return true
    }
}
