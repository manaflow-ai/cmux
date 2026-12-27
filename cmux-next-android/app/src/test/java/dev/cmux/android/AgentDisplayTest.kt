package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Test

class AgentDisplayTest {
    @Test fun relativeSizesMatchIosAndClampToBothBoundaries() {
        val actual = 1f
        assertEquals(listOf(14, 15, 16, 17, 19, 21, 23, 28, 33, 40).map { it / 17f },
            (-3..6).map { AgentDisplayZoom.step(actual, it) })
        assertEquals(14f / 17f, AgentDisplayZoom.step(actual, -4), 0.0001f)
        assertEquals(40f / 17f, AgentDisplayZoom.step(actual, 7), 0.0001f)
        assertEquals(AgentDisplaySettings(1f, true), AgentDisplaySettings())
    }
}
