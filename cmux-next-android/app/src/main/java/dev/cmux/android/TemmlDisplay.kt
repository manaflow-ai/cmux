package dev.cmux.android

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Color as AndroidColor
import android.view.MotionEvent
import android.view.View
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import java.io.IOException
import java.util.Base64
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.flow.first

/** Read once, off the UI thread. Only the three packaged files become active content. */
private object EquationAssets {
    @Volatile private var cached: String? = null

    @Synchronized fun read(context: Context): String {
        cached?.let { return it }
        fun asset(name: String) = context.assets.open("temml/$name").use { it.readBytes() }
        val font = Base64.getEncoder().encodeToString(asset("Temml.woff2"))
        val css = asset("Temml-Local.css").decodeToString().replace("url('Temml.woff2')", "url(data:font/woff2;base64,$font)")
        val library = asset("temml.min.js").decodeToString()
        return "<style>$css</style><script>$library</script>".also { cached = it }
    }
}

/** UTF-8 base64 has no script, attribute or tag delimiters. The message never becomes HTML. */
internal fun equationDocument(assets: String, source: String, rgb: Int, fontSize: Float): String {
    val encoded = Base64.getEncoder().encodeToString(source.encodeToByteArray())
    val ink = (rgb and 0xffffff).toString(16).padStart(6, '0')
    return """
        <!doctype html><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; font-src data:; img-src data:; base-uri 'none'; form-action 'none'">
        $assets
        <style>
        html,body{margin:0;background:transparent;overflow:hidden}
        body{color:#$ink;text-align:center;font-size:${fontSize}px}
        #formula{display:inline-block;width:max-content;padding:3px 0;transform-origin:top left}
        </style>
        <div id="formula"></div>
        <script>
        const box = document.getElementById("formula");
        const text = new TextDecoder().decode(Uint8Array.from(atob("$encoded"), c => c.charCodeAt(0)));
        try {
            temml.render(text, box, {displayMode:true, throwOnError:true, trust:false, maxExpand:500});
            function fit() {
                const width = document.documentElement.clientWidth;
                if (!width || !box.offsetWidth) return;
                const scale = Math.min(1, width / box.offsetWidth);
                box.style.transform = "scale(" + scale + ")";
                document.title = "height-" + Math.ceil(box.offsetHeight * scale);
            }
            document.fonts.ready.then(fit);
            window.addEventListener("resize", fit);
        } catch (_) { document.title = "fallback"; }
        </script>
    """.trimIndent()
}

@SuppressLint("SetJavaScriptEnabled")
@Composable
internal fun TemmlDisplay(source: String, ink: Color, fallback: @Composable () -> Unit) {
    if (source.isBlank() || source.length > 16_384) {
        fallback()
        return
    }
    val context = LocalContext.current.applicationContext
    val size = 18f * LocalDensity.current.fontScale
    key(source, ink, size) {
        var document by remember { mutableStateOf<String?>(null) }
        var measuredHeight by remember { mutableIntStateOf(0) }
        LaunchedEffect(Unit) {
            try {
                document = withContext(Dispatchers.IO) {
                    equationDocument(EquationAssets.read(context), source, ink.toArgb(), size)
                }
                if (withTimeoutOrNull(5_000) { snapshotFlow { measuredHeight }.first { it != 0 } } == null) measuredHeight = -1
            } catch (_: IOException) {
                measuredHeight = -1
            }
        }
        val html = document
        if (measuredHeight < 0 || html == null) {
            fallback()
        } else {
            AndroidView(
                modifier = Modifier.fillMaxWidth().height((if (measuredHeight == 0) 32 else measuredHeight).dp)
                    .semantics { contentDescription = source },
                factory = { host ->
                    object : WebView(host) {
                        override fun onTouchEvent(event: MotionEvent): Boolean = false
                    }.apply {
                        setBackgroundColor(AndroidColor.TRANSPARENT)
                        importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
                        isFocusable = false
                        isClickable = false
                        isLongClickable = false
                        isVerticalScrollBarEnabled = false
                        isHorizontalScrollBarEnabled = false
                        settings.apply {
                            allowFileAccess = false
                            allowContentAccess = false
                            blockNetworkLoads = true
                            domStorageEnabled = false
                            setSupportZoom(false)
                            javaScriptEnabled = true
                        }
                        webViewClient = object : WebViewClient() {
                            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest) = true
                            override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest) =
                                WebResourceResponse("text/plain", "utf-8", null)
                        }
                        webChromeClient = object : WebChromeClient() {
                            override fun onReceivedTitle(view: WebView, title: String?) {
                                if (title == "fallback") measuredHeight = -1
                                if (title?.startsWith("height-") == true) {
                                    measuredHeight = title.removePrefix("height-").toIntOrNull()?.takeIf { it in 1..4096 } ?: -1
                                }
                            }
                        }
                        loadDataWithBaseURL(null, html, "text/html", "UTF-8", null)
                    }
                },
                onRelease = { it.stopLoading(); it.webChromeClient = null; it.destroy() },
                update = {},
            )
        }
    }
}
