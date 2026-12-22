package dev.cmux.android

import android.content.Intent
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

/** Make sure this WebView actually honors interception with direct networking disabled. */
@RunWith(AndroidJUnit4::class)
class BrowserPreviewDeviceTest {
    @Test fun networkBlockedWebViewRequestsOnlyTheApprovedStylesheet() {
        check(BuildConfig.DEBUG)
        val context = InstrumentationRegistry.getInstrumentation().targetContext
        val intent = Intent(context, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
            putExtra("screen", "browser")
        }
        val grant = BrowserAssetGrant(requireNotNull(BrowserPreview.parse("http://localhost:3000/app/index.html")))
        val stylesheet = CountDownLatch(1)
        val loaded = CountDownLatch(1)
        ActivityScenario.launch<MainActivity>(intent).use { owner ->
            lateinit var web: WebView
            owner.onActivity { activity ->
                web = WebView(activity)
                web.prepareBrowser(BrowserState(""), demo = false, preview = true)
                check(web.settings.blockNetworkLoads && !web.settings.javaScriptEnabled)
                web.webViewClient = object : WebViewClient() {
                    override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse {
                        val target = grant.resolve(request.url.toString(), request.method, request.isForMainFrame, request.isRedirect)
                        if (target?.asset == BrowserAssetType.CSS && target.port == 3000) {
                            stylesheet.countDown()
                            return WebResourceResponse("text/css", "UTF-8", "body { color: green; }".byteInputStream())
                        }
                        return WebResourceResponse("text/plain", "UTF-8", "".byteInputStream())
                    }

                    override fun onPageFinished(view: WebView, url: String?) { loaded.countDown() }
                }
                val html = protectedPreviewHtml("<link rel='stylesheet' href='app.css'><body>Preview</body>")
                web.loadDataWithBaseURL(grant.baseUrl, html, "text/html", "UTF-8", null)
            }
            try {
                assertTrue("Preview did not finish", loaded.await(10, TimeUnit.SECONDS))
                assertTrue("Stylesheet was never intercepted", stylesheet.count == 0L)
            } finally {
                owner.onActivity { web.destroy() }
            }
        }
    }
}
