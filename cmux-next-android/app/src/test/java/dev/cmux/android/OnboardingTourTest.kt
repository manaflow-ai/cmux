package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Test

/** Keeps the Android intro captions aligned with the current iOS first-run tour. */
class OnboardingTourTest {
    @Test fun introCaptionsMatchIosCopyAndOrder() {
        assertEquals(
            listOf(
                "Ghostty terminals on your phone, with smooth scrolling.",
                "Agent chats, diff views and session artifacts in one place.",
                "Orchestrate your cmux experience with Chief.",
                "Stream your browser sessions.",
            ),
            TourPage.entries.map { it.caption },
        )
        assertEquals(listOf("terminal", "agent", "chief", "browser"), TourPage.entries.map { it.scene })
    }
}
