package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ChiefTranslationPolicyTest {
    @Test fun regionMatchesButDifferentScriptsDoNot() {
        assertTrue(chiefTranslationLanguageMatches("es-MX", "es"))
        assertTrue(chiefTranslationLanguageMatches("en-US", "en-GB"))
        assertFalse(chiefTranslationLanguageMatches("zh-Hant", "zh-Hans"))
        assertFalse(chiefTranslationLanguageMatches("fr", "en"))
    }

    @Test fun onlyInstalledPairsStartWithoutAnExplicitDownload() {
        assertTrue(chiefTranslationCanStart(ChiefTranslationAvailability.INSTALLED))
        assertFalse(chiefTranslationCanStart(ChiefTranslationAvailability.DOWNLOADABLE))
        assertFalse(chiefTranslationCanStart(ChiefTranslationAvailability.UNSUPPORTED))
    }

    @Test fun captionsAndIndicatorMatchIosCopy() {
        val translated = ChiefTranslationEntry("Hola", "es", ChiefTranslationPhase.TRANSLATED, "Hello")
        assertEquals("Show Original", chiefTranslationCaption(translated))
        assertEquals("View Translation", chiefTranslationCaption(translated.copy(showsOriginal = true)))
        val spanish = chiefTranslationLanguageName("es")
        assertEquals("Translating $spanish", chiefTranslationIndicatorText(ChiefTranslationAvailability.INSTALLED, "es"))
        assertEquals(
            "Translation will begin when $spanish is downloaded",
            chiefTranslationIndicatorText(ChiefTranslationAvailability.DOWNLOADABLE, "es"),
        )
    }

    @Test fun restoreRequiresALiveScopedTargetAndALanguageCode() {
        val key = requireNotNull(chiefTranslationKey(false, "t", "m", "c", "en-US"))
        assertEquals(null, chiefTranslationKey(true, "t", "m", "c", "en-US"))
        assertEquals(null, chiefTranslationKey(false, "t", "m", null, "en-US"))
        assertEquals(null, chiefTranslationKey(false, "t", "m", "a.b", "en-US"))
        assertFalse(key == chiefTranslationKey(false, "other", "m", "c", "en-US"))
        assertFalse(key == chiefTranslationKey(false, "t", "m", "c", "zh-Hant"))
        val saved = AccountPreferencePolicy.capture(mapOf(key to "es-MX"), false)
        assertEquals("es-MX", AccountPreferencePolicy.restore(saved, false)[key])
        assertTrue(AccountPreferencePolicy.restore(saved, true).isEmpty())
        saved.put(key, "message text")
        assertTrue(AccountPreferencePolicy.restore(saved, false).isEmpty())
    }

    @Test fun frameworkBatchesAreBoundedByTextSizeCountAndLanguage() {
        fun pending(tag: String, length: Int) =
            ChiefTranslationEntry("a".repeat(length), tag, ChiefTranslationPhase.TRANSLATING)
        val available = linkedMapOf(
            "done" to pending("en", 1).copy(phase = ChiefTranslationPhase.TRANSLATED),
            "one" to pending("es", 8192), "two" to pending("de", 1),
            "three" to pending("es", 8192), "four" to pending("es", 1),
        )
        assertEquals(listOf("one", "three"), chiefTranslationBatch(available).keys.toList())
        assertEquals(16, chiefTranslationBatch((0..20).associate { "$it" to pending("it", 1) }).size)
    }
}
