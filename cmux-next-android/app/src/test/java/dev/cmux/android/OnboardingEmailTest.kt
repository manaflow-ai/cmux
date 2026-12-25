package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Test

class OnboardingEmailTest {
    @Test fun emailFixturesNeverResumeAnUnsentLiveCode() {
        for (route in listOf("email", "signin", "email-code", "email-error")) {
            assertEquals(EmailEntry.Page.ADDRESS, EmailEntry.page(route, preview = false))
        }
        assertEquals(EmailEntry.Page.ADDRESS, EmailEntry.page("email", preview = true))
        assertEquals(EmailEntry.Page.CODE, EmailEntry.page("email-code", preview = true))
        assertEquals(EmailEntry.Page.ERROR, EmailEntry.page("email-error", preview = true))
        for (route in listOf("welcome", "emails", "email:someone@example.com", "email-code-extra")) {
            assertEquals(null, EmailEntry.page(route, preview = true))
        }
    }

    @Test
    fun acceptsTypedAndPastedLettersAndDigits() {
        assertEquals("FWT88N", EmailEntry.insert("FWT", "88n"))
        assertEquals("FWT88N", EmailEntry.insert("AB", "fwt-88n"))
        assertEquals("FWT88N", EmailEntry.insert("FWT88N", "7"))
        assertEquals("FWT88N", EmailEntry.insert("", "ｆｗｔ－８８ｎ"))
        assertEquals("123456", EmailEntry.insert("", "١٢٣ ۴۵۶"))
        assertEquals("123456", EmailEntry.insert("", "१२३४५६"))
    }

    @Test
    fun prefersCodeOverOtherSixCharacterWordsAndTimestamps() {
        assertEquals("FWT88N", EmailEntry.insert("FW", "Your code is FWT88N, valid until 10:30pm."))
        assertEquals("FWTXQN", EmailEntry.insert("", "Your sign-in code\n\nFWTXQN\n\nPlease ignore it otherwise."))
        assertEquals("FWT88N", EmailEntry.insert("", "Your code is FWT - 88N."))
        assertEquals("123456", EmailEntry.insert("", "Code 123 456. Reply STOP to opt out"))
        assertEquals("FWT88N", EmailEntry.insert("", "Your code is fwt-88n"))
    }

    @Test
    fun invalidPasteDoesNotReplacePartialEntry() {
        for (invalid in listOf("", "   \n", "!!", "ßéü", "https://example.org/sign-in")) {
            assertEquals("FW", EmailEntry.insert("FW", invalid))
        }
    }

    @Test
    fun resendCountsDownFromThirtyWithoutExpiringEarly() {
        val deadline = EmailEntry.resendMs + 1_000L
        assertEquals(30, EmailEntry.secondsLeft(deadline, 1_000L))
        assertEquals(30, EmailEntry.secondsLeft(deadline, 1_999L))
        assertEquals(29, EmailEntry.secondsLeft(deadline, 2_000L))
        assertEquals(1, EmailEntry.secondsLeft(deadline, 30_999L))
        assertEquals(0, EmailEntry.secondsLeft(deadline, 31_000L))
        assertEquals(0, EmailEntry.secondsLeft(deadline, 90_000L))
    }
}
