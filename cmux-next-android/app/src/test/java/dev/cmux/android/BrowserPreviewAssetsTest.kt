package dev.cmux.android

import org.junit.Assert.*
import org.junit.Test

class BrowserPreviewAssetsTest {
    private fun newGrant() = BrowserAssetGrant(
        BrowserPreview.parse("http://localhost:4000/docs/index.html?view=inline#section")!!,
    )

    @Test fun sameGrantResolvesOnlyStaticAssetsOnItsOriginalPort() {
        val grant = newGrant()
        assertTrue(grant.baseUrl.endsWith(".invalid/docs/"))
        val asset = grant.resolve(grant.baseUrl + "theme/site.css", "GET", false, false)!!
        assertEquals(4000, asset.port)
        assertEquals(
            "GET /docs/theme/site.css HTTP/1.1\r\nHost: localhost:4000\r\n" +
                "Accept: text/css\r\nAccept-Encoding: identity\r\nConnection: close\r\n\r\n",
            asset.request().decodeToString(),
        )
        for ((path, type) in mapOf(
            "x.jpg" to "image/jpeg", "y.JPEG" to "image/jpeg", "a.png" to "image/png",
            "b.gif" to "image/gif", "c.webp" to "image/webp", "face.woff" to "font/woff",
            "face.woff2" to "font/woff2",
        )) {
            assertEquals(type, grant.resolve(grant.baseUrl + path, "GET", false, false)?.asset?.mime)
        }
    }

    @Test fun deniesOtherOriginsEvenForAnotherPreviewOfTheSamePage() {
        val grant = newGrant()
        val url = grant.baseUrl + "image.png"
        assertNull(newGrant().resolve(url, "GET", false, false))
        assertNull(grant.resolve(url, "GET", true, false))
        assertNull(grant.resolve(url, "GET", false, true))
        assertNull(grant.resolve(url, "POST", false, false))
        for (address in listOf(
            "http://localhost:4000/file.css", "https://example.org/image.png", "file:///Users/demo/file.css",
            url.replace("https://", "http://"), url.replace("https://", "other@"),
            url.replace(".invalid", ".invalid.evil.test"), url.replace(".invalid", ".invalid:443"),
        )) assertNull(address, grant.resolve(address, "GET", false, false))
    }

    @Test fun refusesScriptsDynamicEndpointsAndAmbiguousPaths() {
        val grant = newGrant()
        for (path in listOf(
            "../secret.css", ".private/style.css", "./a.jpg", "images//a.png", "main.js", "a.svg", "a.svgz",
            "a.svg?x=.png", "page.html", "a.png?query", "foo#bar.jpg", "a.html;test.css", "a.txt", "a.pdf",
            "test%2Ffoo.css", "%2e%2e/path.png", "folder\\file.css", "b%0d%0a.png", "x".repeat(2048) + ".jpg",
        )) assertNull(path, grant.resolve(grant.baseUrl + path, "GET", false, false))
    }

    @Test fun requestAndByteBudgetsArePerGrant() {
        val grant = newGrant()
        repeat(64) { assertNotNull(grant.resolve(grant.baseUrl + "$it.png", "GET", false, false)) }
        assertNull(grant.resolve(grant.baseUrl + "next.png", "GET", false, false))
        val limited = newGrant()
        assertTrue(limited.acceptFrame(16 * 1024 * 1024 - 1))
        assertFalse(limited.acceptFrame(2))
        assertNull(limited.resolve(limited.baseUrl + "next.png", "GET", false, false))
    }

    @Test fun policyPrecedesAllUntrustedContentAndForbidsExecution() {
        val content = "<html><head><base href='https://example.org'></head></html>"
        val marked = protectedPreviewHtml(content)
        assertTrue(marked.endsWith(content))
        for (directive in listOf(
            "default-src 'none'", "connect-src 'none'", "script-src 'none'", "base-uri 'none'",
            "form-action 'none'", "frame-src 'none'", "no-referrer", "img-src 'self'", "font-src 'self'",
        )) assertTrue(directive, marked.indexOf(directive) in 0 until marked.indexOf(content))
    }
}
