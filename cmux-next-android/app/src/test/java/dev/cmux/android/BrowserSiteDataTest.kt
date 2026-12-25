package dev.cmux.android

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class BrowserSiteDataTest {
    private val address = "https://docs.example.org/start"
    private val now = 1_700_000_000_000
    private fun cookie(domain: String, expiry: Long? = null) = JSONObject()
        .put("domain", domain).put("name", "sample").put("value", "fixture")
        .put("secure", true).put("http_only", true).put("same_site", "lax").put("expires_ms", expiry)
    private fun storage(origin: String) = JSONObject().put("origin", origin)
        .put("items", JSONArray().put(JSONArray().put("local-test").put("synthetic")))
    private fun frame(
        cookies: List<JSONObject> = listOf(cookie("docs.example.org")),
        storage: List<JSONObject> = emptyList(),
        site: String = "example.org", url: String = address,
    ) = JSONObject().put("v", 1).put("url", url).put("site", site)
        .put("cookies", JSONArray(cookies)).put("local_storage", JSONArray(storage)).toString().encodeToByteArray()

    @Test fun bindsReceiptToTheExactConsentedPageAndSite() {
        val input = frame()
        assertNotNull(BrowserSiteData.decode(input, address, now))
        for (other in listOf("https://docs.example.org/other", "http://docs.example.org/start",
            "https://other.example.org/start", "https://example.org/start", "https://localhost:3000"))
            assertNull(BrowserSiteData.decode(input, other, now))
        for (other in listOf("org", "example.org.evil", "other.org", ""))
            assertNull(BrowserSiteData.decode(frame(site = other), address, now))
        assertNull(BrowserSiteData.decode(frame(site = "co.uk", url = "https://a.co.uk"), "https://a.co.uk", now))
    }

    @Test fun checksExpiryScopeAndOriginWithoutDescribingValues() {
        val receipt = requireNotNull(BrowserSiteData.decode(frame(
            listOf(cookie(".example.org", now + 10000), cookie("docs.example.org"),
                cookie("login.example.org"), cookie("docs.example.org", now), cookie("other.org"),
                cookie("example.org"), cookie(".org"), cookie("docs.example.org", now - 1)),
            listOf(storage("https://docs.example.org"), storage("https://login.example.org"),
                storage("http://docs.example.org"), storage("https://docs.example.org:3000"),
                storage("https://docs.example.org/wrong"), storage("https://other.org"))), address, now))
        assertEquals(2, receipt.cookieCount)
        assertEquals(1, receipt.itemCount)
        assertEquals("BrowserSiteData(cookies=2, items=1)", receipt.toString())
    }

    @Test fun malformedAttributesAndOversizedFramesNeverReachAProfile() {
        for (entry in listOf(
            cookie(".example.org").put("path", "/; unsupported"),
            cookie(".example.org").put("name", "a=b"),
            cookie(".example.org").put("value", "a\nb"),
            cookie(".example.org").put("secure", false).put("same_site", "none"),
            cookie(".example.org").put("expires_ms", "unknown"),
            cookie(".example.org").put("secure", "true"),
        )) assertNull(BrowserSiteData.decode(frame(listOf(entry)), address, now))
        assertNull(BrowserSiteData.decode(frame(listOf(cookie(".example.org").put("value", "x".repeat(2 * 1024 * 1024)))), address, now))
        assertNull(BrowserSiteData.decode(ByteArray(4 * 1024 * 1024 + 1), address, now))
        assertNull(BrowserSiteData.decode("invalid JSON".encodeToByteArray(), address, now))
    }

    @Test fun theCurrentMacAndTheListedTabMustMatch() {
        val source = BrowserPageSource("team-one", "mac-one", "45", address)
        val active = WsTab("45", "Demo", "browser", surface = "45", url = address)
        assertTrue(source.matches(active))
        assertFalse(source.matches(active.copy(kind = "terminal")))
        assertFalse(source.matches(active.copy(surface = "49")))
        assertFalse(source.matches(active.copy(url = "https://other.example.org")))
        assertFalse(source.matches(active.copy(surface = null)))
        assertFalse(BrowserPageSource("", "mac-one", "45", address).matches(active))
        assertFalse(BrowserPageSource("team-one", "", "45", address).matches(active))
    }

    @Test fun versionCapabilityAndPerMacConsentAreBothRequired() {
        val off = setOf("site-data-switch-v1")
        val available = off + "site-data-handoff-v1"
        assertEquals(BrowserOffer.Disabled, browserOffer(off, "allow"))
        assertEquals(BrowserOffer.Disabled, browserOffer(available, "deny"))
        assertEquals(BrowserOffer.Unsupported, browserOffer(emptySet(), "allow"))
        assertEquals(BrowserOffer.Unsupported, browserOffer(setOf("site-data-handoff-v1"), "allow"))
        assertEquals(BrowserOffer.Ask, browserOffer(available, null))
        assertEquals(BrowserOffer.Ask, browserOffer(available, "ask"))
        assertEquals(BrowserOffer.Allowed, browserOffer(available, "allow"))
    }
}
