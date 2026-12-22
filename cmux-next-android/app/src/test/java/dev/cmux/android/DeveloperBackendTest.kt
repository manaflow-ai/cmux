package dev.cmux.android

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class DeveloperBackendTest {
    @Test fun acceptsOnlyCanonicalDevelopmentPreviewTailnetAndPublicOrigins() {
        assertEquals(
            "https://cmux-api-development.debussy.workers.dev",
            DeveloperBackend.allowedOrigin("https://cmux-api-development.debussy.workers.dev"),
        )
        assertEquals(
            "https://cmux-api-preview-12.debussy.workers.dev",
            DeveloperBackend.allowedOrigin("https://CMUX-API-PREVIEW-12.debussy.workers.dev/"),
        )
        assertEquals(
            "https://cmux-dev-backend-1.tail137216.ts.net:3850",
            DeveloperBackend.allowedOrigin("https://cmux-dev-backend-1.tail137216.ts.net:3850"),
        )
        assertEquals(
            "https://api.s7.wdev.cmux.dev",
            DeveloperBackend.allowedOrigin("https://API.s7.wdev.cmux.dev"),
        )
    }

    @Test fun refusesNewlinesCredentialsPathsQueriesOtherDomainsAndInvalidSlots() {
        for (value in listOf(
            "", "dev", "https://attacker.example", "http://cmux-dev-backend-1.tail137216.ts.net:3850",
            "https://cmux-dev-backend-1.tail9999.ts.net:3850", "https://cmux-dev-backend-1.tail137216.ts.net/v1",
            "https://cmux-dev-backend-1.tail137216.ts.net?x=1", "https://user@cmux-dev-backend-1.tail137216.ts.net",
            "https://a.b.tail137216.ts.net", "https://api.s.wdev.cmux.dev", "https://api.s7777.wdev.cmux.dev",
            "https://mobile.s7.wdev.cmux.dev", "https://cmux-api-preview-0.debussy.workers.dev",
            "https://cmux-api-development.debussy.workers.dev\nhttps://attacker.example",
        )) assertNull(value, DeveloperBackend.allowedOrigin(value))
    }

    @Test fun derivesMobileOnlyForPrivateAndPublicStacks() {
        for (slot in listOf("s0", "s007", "s999")) {
            val origin = "https://api.$slot.wdev.cmux.dev"
            assertEquals(origin, DeveloperBackend.allowedOrigin(origin))
            assertEquals("https://mobile.$slot.wdev.cmux.dev", DeveloperBackend.mobileFor(origin))
        }
        assertNull(DeveloperBackend.allowedOrigin("https://cmux-api-preview-4294967296.debussy.workers.dev"))
        assertEquals(
            "https://cmux-dev-backend-1.tail137216.ts.net:3851",
            DeveloperBackend.mobileFor("https://cmux-dev-backend-1.tail137216.ts.net:3850"),
        )
        assertEquals(
            "https://mobile.s7.wdev.cmux.dev",
            DeveloperBackend.mobileFor("https://api.s7.wdev.cmux.dev"),
        )
        assertNull(DeveloperBackend.mobileFor("https://cmux-api-development.debussy.workers.dev"))
        assertNull(DeveloperBackend.mobileFor("https://cmux-dev-backend-1.tail137216.ts.net"))
    }

    @Test fun onlyTaggedDebugSpacesCanReadAnOverride() {
        assertTrue(DeveloperBackend.isTaggedDebugBuild("dev:pixel-dev"))
        assertFalse(DeveloperBackend.isTaggedDebugBuild("dev:android-parity"))
        assertFalse(DeveloperBackend.isTaggedDebugBuild(""))
    }
}
