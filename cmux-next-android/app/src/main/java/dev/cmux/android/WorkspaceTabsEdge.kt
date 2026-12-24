package dev.cmux.android

import kotlin.math.abs

/** Native edge-pop ownership, expressed independently of Android navigation APIs. */
internal object WorkspaceEdgeBackSwipe {
    const val stripWidth = 20f
    const val contentPopSlop = 30f
    enum class Owner { Back, PageHistory, Page }
    fun leadingDistance(x: Float, width: Float, rightToLeft: Boolean): Float =
        if (rightToLeft) width - x else x
    fun owner(touchDownX: Float, width: Float, rightToLeft: Boolean = false, canPop: Boolean,
        excluded: Boolean = false, webPageHasHistory: Boolean = false): Owner {
        if (!canPop || excluded || leadingDistance(touchDownX, width, rightToLeft) > stripWidth) return Owner.Page
        return if (webPageHasHistory) Owner.PageHistory else Owner.Back
    }
    fun shouldBegin(touchDownX: Float?, touchDownY: Float?, x: Float, y: Float, width: Float,
        rightToLeft: Boolean = false, canPop: Boolean = true): Boolean {
        if (!canPop) return false
        if (touchDownX == null || touchDownY == null) return leadingDistance(x, width, rightToLeft) <= stripWidth + contentPopSlop
        if (leadingDistance(touchDownX, width, rightToLeft) > stripWidth) return false
        val across = if (rightToLeft) touchDownX - x else x - touchDownX
        return across > 0f && across > abs(y - touchDownY)
    }
}
