package dev.cmux.android

import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import android.widget.Toast
import android.os.Bundle
import android.view.View
import android.webkit.WebView
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.LaptopMac
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.platform.LocalView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.findViewTreeLifecycleOwner
import java.util.WeakHashMap
import kotlinx.coroutines.CancellationException

internal val LocalBrowserOverview = staticCompositionLocalOf<() -> Unit> { {} }

// Keep a short in-memory history for tabs that leave composition. Navigation
// data never enters SharedPreferences, a saved Activity state or a URL log.
private data class BrowserNavigation(val initial: String, val pages: Bundle, val x: Int, val y: Int)
private val browserVisits = WeakHashMap<WorkspaceSource, LinkedHashMap<Pair<String, String>, BrowserNavigation>>()

internal fun forgetAllBrowserHistory() { browserVisits.clear() }

internal fun forgetBrowserHistory(macIds: List<String>) {
    browserVisits.values.forEach { entries -> entries.keys.removeAll { (mac, _) -> mac in macIds } }
}

/** Reject a replacement entry after a redirect or history truncation, even at the same index. */
internal fun browserHistoryMove(index: Int, cursor: Int, heldUrl: String?, currentUrl: String?): Int? {
    if (index < 0 || cursor < 0 || index == cursor || heldUrl.isNullOrBlank() || heldUrl != currentUrl) return null
    return index - cursor
}

/** Keeps stale WebView callbacks from touching a renderer after AndroidView releases it. */
internal class BrowserViewLease<T : Any> {
    private var active: T? = null

    fun attach(view: T) { active = view }

    fun release(view: T) {
        if (active === view) active = null
    }

    fun isCurrent(view: T?): Boolean = view != null && active === view
}

@Composable
fun BrowserRoute(start: String, tabId: String, open: (String) -> Unit) {
    val demo = LocalDemo.current
    val mac = LocalWorkspaceMac.current.orEmpty()
    val prefs = LocalPrefs.current
    val tab = LocalWorkspaceTab.current
    val initial = tab?.url.orEmpty()
    val scene = if (demo) start else "browser"
    key(tabId, mac, demo) {
        var preferenceRevision by remember { mutableIntStateOf(0) }
        DisposableEffect(prefs) {
            val listener = android.content.SharedPreferences.OnSharedPreferenceChangeListener { _, changed ->
                if (changed == "browserOpenDefault") preferenceRevision++
            }
            prefs.registerOnSharedPreferenceChangeListener(listener)
            onDispose { prefs.unregisterOnSharedPreferenceChangeListener(listener) }
        }
        var explicitChoice by rememberSaveable { mutableStateOf(false) }
        var mirror by rememberSaveable {
            // The browser-* demo scenes exercise the local, network-disabled
            // WebView. Only stream-browser exercises the mirrored Mac surface.
            mutableStateOf(start.startsWith("stream-browser") || !demo && browserTabMirror(
                initial, prefs.getString("browserOpenDefault", DEFAULT_BROWSER_OPEN_PLACEMENT), false, false,
            ))
        }
        LaunchedEffect(preferenceRevision, initial, demo) {
            if (!demo && !explicitChoice && !start.startsWith("stream-browser")) {
                mirror = browserTabMirror(
                    initial, prefs.getString("browserOpenDefault", DEFAULT_BROWSER_OPEN_PLACEMENT), false, mirror,
                )
            }
        }
        var mirrorUrl by remember { mutableStateOf(initial) }
        var signInPrompt by remember { mutableStateOf(demo && scene == "browser-signin") }
        if (mirror) {
            Box(Modifier.fillMaxSize()) {
                CompositionLocalProvider(LocalWorkspaceTab provides tab?.copy(url = mirrorUrl)) {
                    StreamRoute("stream-browser", tabId, open)
                }
                IconButton(
                    onClick = { explicitChoice = true; mirror = false },
                    modifier = Modifier.align(Alignment.TopEnd).padding(8.dp),
                    colors = IconButtonDefaults.filledTonalIconButtonColors(),
                ) { Icon(Icons.Default.LaptopMac, "Open on Android") }
            }
        } else {
            NativeBrowserRoute(scene, initial, mac, tabId, demo, signInPrompt, { signInPrompt = it }) { currentUrl ->
                // Explicitly mirroring a page opened through the address bar should
                // use that URL, not the one the workspace started with.
                mirrorUrl = currentUrl
                explicitChoice = true
                mirror = true
            }
        }
    }
}

@Composable
private fun NativeBrowserRoute(
    scene: String,
    initial: String,
    mac: String,
    tabId: String,
    demo: Boolean,
    signInPrompt: Boolean,
    requestSignIn: (Boolean) -> Unit,
    showMirror: (String) -> Unit,
) {
    val prefs = LocalPrefs.current
    val live = LocalLive.current
    val showOverview by rememberUpdatedState(LocalBrowserOverview.current)
    val source = workspaceSource()
    val rememberedPages = remember(source) { browserVisits.getOrPut(source) { linkedMapOf() } }
    val visitKey = mac to tabId
    val clipboard = LocalClipboardManager.current
    val context = LocalContext.current
    val colors = MaterialTheme.colorScheme
    val initialUrl = initial.ifBlank {
        when {
            !demo -> ""
            scene in setOf("browser-signin", "browser-signin-disabled") -> "https://example.org"
            else -> "http://localhost:3000"
        }
    }
    val state = remember {
        BrowserState(initialUrl).apply {
            when (scene) {
                "browser-error" -> error = BrowserProblem.Offline
                "browser-signin-disabled" -> notice = "Sharing cookies and site data is off on this Mac."
                "browser-localhost-down" -> error = BrowserProblem.Localhost
                "browser-loading" -> progress = 38
                "browser-download" -> download = "https://example.org/report.pdf"
                "browser-address", "browser-find", "browser-history", "browser-menu" ->
                    panel = scene.substringAfter('-')
            }
        }
    }
    var attempts by remember { mutableIntStateOf(0) }
    var page by remember { mutableStateOf(initialUrl) }
    var generation by remember { mutableIntStateOf(0) }
    var view by remember { mutableStateOf<WebView?>(null) }
    var profileReady by remember { mutableStateOf(false) }
    var previewApproved by remember { mutableStateOf<String?>(null) }
    var previewPending by remember {
        mutableStateOf(initialUrl.takeIf { demo && scene == "browser-localhost-consent" })
    }
    var stopped by remember { mutableStateOf(false) }
    // onRelease runs while Compose is disposing the node. Keep this outside
    // Compose state so stale callbacks can be rejected without re-entering the
    // SlotTable during disposal.
    val browserLease = remember { BrowserViewLease<WebView>() }
    val mirror: () -> Unit = { showMirror(state.url) }
    var restored by remember { mutableStateOf(false) }
    val tab by rememberUpdatedState(LocalWorkspaceTab.current)
    val signInChoice = if (demo) "ask" else prefs.getString("browserSignIns.$mac", "ask")
    val consent = remember { BrowserConsentRequest() }
    var explicitSignIn by remember { mutableIntStateOf(-1) }
    val origin = remember(live, mac, initial, tab?.surface) {
        BrowserPageSource(live.teamId.value.orEmpty(), mac, tab?.surface.orEmpty(), initial)
    }
    val lifecycle = LocalView.current.findViewTreeLifecycleOwner()?.lifecycle
    DisposableEffect(view, lifecycle) {
        val browser = view
        val observer = LifecycleEventObserver { _, event ->
            if (browserLease.isCurrent(browser)) {
                when (event) {
                    Lifecycle.Event.ON_RESUME -> if (browser != null && (demo || browserProfileActive(browser))) browser.onResume()
                    Lifecycle.Event.ON_PAUSE -> {
                        consent.answer(BrowserConsent.Cancel)
                        if (!demo && state.progress in 1..99 && BrowserPreview.parse(page) != null) {
                            stopped = true
                            state.progress = 0
                            browser?.stopLoading()
                        }
                        state.closePreview()
                        browser?.onPause()
                    }
                    else -> Unit
                }
            }
        }
        lifecycle?.addObserver(observer)
        onDispose { lifecycle?.removeObserver(observer) }
    }
    val macName = source.macs.firstOrNull { it.id == mac }?.name ?: "your Mac"

    // Never enable public web scripts in a WebView previously given untrusted
    // markup from a Mac file or an HTTP localhost preview.
    fun isolated(url: String) = BrowserUrlPolicy.isHtmlFile(url) || BrowserPreview.parse(url) != null
    fun history(offset: Int) {
        state.error = null
        view?.takeIf(browserLease::isCurrent)?.goBackOrForward(offset)
    }

    fun navigate(url: String) {
        state.closePreview()
        state.endSiteImport()
        state.notice = null
        state.panel = null
        state.error = null
        if (!demo && isolated(url) != isolated(page)) {
            generation++
            state.canBack = false
            state.canForward = false
            restored = false
        }
        stopped = false
        state.url = url
        page = url
        attempts++
    }
    fun reload() {
        if (state.progress in 1..99) {
            stopped = true
            state.closePreview()
            state.endSiteImport()
            view?.takeIf(browserLease::isCurrent)?.stopLoading()
            state.progress = 0
        } else if (stopped || state.error != null || !profileReady) {
            if (state.error == BrowserProblem.Renderer || state.error == BrowserProblem.Profile) generation++
            navigate(state.url)
        } else if (demo || BrowserUrlPolicy.isHtmlFile(state.url) || BrowserPreview.parse(state.url) != null) {
            navigate(state.url)
        } else view?.takeIf(browserLease::isCurrent)?.reload()
    }
    fun closePanel() {
        if (state.panel == "find") view?.takeIf(browserLease::isCurrent)?.clearMatches()
        state.panel = null
    }

    val pageActions = browserActions(state, context, clipboard, ::reload)
    WorkspacePageActionList(pageActions)

    BackHandler(enabled = state.panel != null || state.canBack) {
        if (state.panel != null) closePanel() else history(-1)
    }

    val findPreviewInk = if (demo && scene == "browser-find") colors.onBackground.toArgb() else null
    LaunchedEffect(profileReady, view, page, attempts, previewApproved, stopped, findPreviewInk) {
        val browser = view ?: return@LaunchedEffect
        if (!browserLease.isCurrent(browser) || stopped || !profileReady || browser.tag != generation || (demo && attempts == 0 && scene in listOf("browser-error", "browser-loading", "browser-localhost-down"))) {
            return@LaunchedEffect
        }
        if (!demo && !browserProfileActive(browser)) return@LaunchedEffect
        if (restored && attempts == 0) return@LaunchedEffect
        val load = attempts
        fun current() = browserLease.isCurrent(browser) && load == attempts && browser.tag == generation &&
            !stopped && browserProfileActive(browser)
        val preview = BrowserPreview.parse(page)
        browser.stopLoading()
        when {
            demo -> {
                if (page != initialUrl && page.isNotBlank()) {
                    state.error = BrowserProblem.Demo
                } else if (findPreviewInk != null) {
                    // Give WebView's real Find on Page two matches, even when offline.
                    val ink = (findPreviewInk and 0xffffff).toString(16).padStart(6, '0')
                    val html = protectedPreviewHtml(
                        """
                        <meta name="viewport" content="width=device-width,initial-scale=1">
                        <title>Workspace guide</title>
                        <style>
                            body { margin: 24px auto; padding: 0 24px; max-width: 36rem;
                                   color: #$ink; font: 17px/1.5 system-ui, sans-serif; }
                            h1 { margin: 0; font-size: 26px; line-height: 1.2; }
                            p { margin: 12px 0; }
                        </style>
                        <h1>Workspace guide</h1>
                        <p>Open a workspace to see your chats, terminals, and browser tabs together.</p>
                        """.trimIndent(),
                    )
                    browser.loadDataWithBaseURL(null, html, "text/html", "UTF-8", null)
                } else {
                    // Match the empty iOS Preview without loading a synthetic document.
                    browser.loadUrl("about:blank")
                }
            }
            page.isBlank() || page == "about:blank" -> browser.loadUrl("about:blank")
            preview != null && previewApproved != page -> previewPending = page
            preview != null || (BrowserUrlPolicy.isHtmlFile(page) && page == initial) -> {
                state.progress = 1
                try {
                    val html = if (preview != null) live.previewBrowserPage(mac, preview) else live.readBrowserHtml(mac, page)
                    if (!current() || lifecycle?.currentState?.isAtLeast(Lifecycle.State.RESUMED) != true) return@LaunchedEffect
                    // A fresh non-routable origin serves only approved same-port static assets.
                    // Mac files get no origin, network, scripts, device files or native bridge.
                    val assets = preview?.let { BrowserPreviewAssets(live, mac, it) }
                    state.assets = assets
                    browser.settings.javaScriptEnabled = false
                    browser.settings.blockNetworkLoads = true
                    browser.loadDataWithBaseURL(assets?.baseUrl, assets?.protect(html) ?: html, "text/html", "UTF-8", null)
                } catch (e: CancellationException) {
                    throw e
                } catch (_: Exception) {
                    state.progress = 0
                    state.error = if (preview != null) BrowserProblem.Localhost else BrowserProblem.File
                }
            }
            BrowserUrlPolicy.isAllowed(page) -> {
                if ((load == 0 || load == explicitSignIn) && origin.url == page && origin.matches(tab)) {
                    state.progress = 1
                    val retired = consent.prepare(live, origin, prefs, browser, state) {
                        current() && origin.matches(tab) && state.url == origin.url &&
                            lifecycle?.currentState?.isAtLeast(Lifecycle.State.RESUMED) == true
                    }
                    if (retired) {
                        generation++
                        state.progress = 0
                        navigate(page)
                        return@LaunchedEffect
                    }
                    if (!current()) return@LaunchedEffect
                }
                browser.settings.blockNetworkLoads = false
                browser.enableWebScripts()
                browser.loadUrl(page)
            }
            else -> state.error = if (page.startsWith("http:", true)) BrowserProblem.Insecure else BrowserProblem.MacOnly
        }
    }

    Column(Modifier.fillMaxSize().background(colors.background)) {
        Box(Modifier.fillMaxWidth().weight(1f)) {
            if (state.error != BrowserProblem.Renderer && state.error != BrowserProblem.Profile) {
                key(generation) {
                    AndroidView(
                        factory = { ctx ->
                            WebView(ctx).also { web ->
                                profileReady = assignBrowserProfile(web, mac, demo)
                                web.tag = generation
                                web.isSaveEnabled = false
                                if (profileReady) {
                                    web.prepareBrowser(state, demo, isolated(page)) { showOverview() }
                                    val saved = rememberedPages.remove(visitKey)
                                    if (!demo && !isolated(page) && attempts == 0 && saved != null && initial == saved.initial) {
                                        web.enableWebScripts()
                                        restored = web.restoreState(saved.pages) != null
                                        if (restored) {
                                            state.onPageChange(web, web.url)
                                            web.post { if (browserLease.isCurrent(web)) web.scrollTo(saved.x, saved.y) }
                                        }
                                    }
                                } else {
                                    state.error = BrowserProblem.Profile
                                }
                                browserLease.attach(web)
                                view = web
                            }
                        },
                        modifier = Modifier.fillMaxSize().testTag("browser.webView"),
                        update = {
                            it.setBackgroundColor(colors.background.toArgb())
                            it.visibility = if (state.error == null && (demo || browserProfileActive(it))) View.VISIBLE else View.INVISIBLE
                        },
                        onRelease = { web ->
                            // AndroidView.onRelease runs while Compose is removing the node.
                            // Do not write Compose state here. Re-entering composition during
                            // SlotTable disposal can corrupt the slot gap when ActivityScenario
                            // destroys this screen after a preview consent is cancelled.
                            browserLease.release(web)
                            if (state.error != BrowserProblem.Renderer && state.error != BrowserProblem.Profile) {
                                if (!demo && profileReady && browserProfileActive(web) && state.error == null && web.tag == generation && BrowserUrlPolicy.isAllowed(state.url)) {
                                    val pages = Bundle()
                                    val list = runCatching { web.saveState(pages) }.getOrNull()
                                    if (list != null && (0 until list.size).all {
                                            BrowserUrlPolicy.isAllowed(list.getItemAtIndex(it).url.orEmpty())
                                        }) {
                                        if (rememberedPages.size >= 8) rememberedPages.remove(rememberedPages.keys.first())
                                        rememberedPages[visitKey] = BrowserNavigation(initial, pages, web.scrollX, web.scrollY)
                                    }
                                }
                                web.stopLoading()
                                web.onPause()
                                web.setFindListener(null)
                                web.webChromeClient = null
                            }
                            web.destroy()
                            releaseBrowserProfile(web)
                        },
                    )
                }
            }
            state.error?.let { problem ->
                BrowserUnavailable(problem, state.url, { reload() }, mirror)
            }
        }
        state.notice?.let { message ->
            TextButton({ state.notice = null }) { Text(message) }
        }
        val web = view
        fun visit(index: Int, heldUrl: String?) {
            if (web == null || !browserLease.isCurrent(web)) return
            val current = web.copyBackForwardList()
            if (index !in 0 until current.size) return
            val move = browserHistoryMove(index, current.currentIndex, heldUrl, current.getItemAtIndex(index)?.url)
            if (move != null && web.canGoBackOrForward(move)) history(move)
        }
        if (state.panel == "find") {
            BrowserInput(
                find = true,
                value = state.findText,
                update = { text ->
                    state.findText = text
                    if (text.isEmpty()) {
                        web?.takeIf(browserLease::isCurrent)?.clearMatches()
                        state.matches = ""
                    } else web?.takeIf(browserLease::isCurrent)?.findAllAsync(text)
                },
                matches = state.matches,
                next = { web?.takeIf(browserLease::isCurrent)?.findNext(it) },
                close = ::closePanel,
            )
        } else if (state.panel == "address") {
            var draft by remember { mutableStateOf(state.url) }
            var invalid by remember { mutableStateOf(false) }
            if (invalid) Text("Check the address and try again.", color = colors.error, modifier = Modifier.padding(horizontal = 16.dp))
            BrowserInput(
                find = false,
                value = draft,
                update = { draft = it; invalid = false },
                next = {
                    val url = BrowserUrlPolicy.addressOrSearch(draft, prefs.getString("browserSearchEngine", "Google"))
                    if (url == null) invalid = true else navigate(url)
                },
                close = ::closePanel,
            )
        } else {
            val canSignIn = signInChoice != "deny" && (demo || (origin.url == state.url && origin.matches(tab)))
            fun choose(choice: String) {
                closePanel()
                when (choice) {
                    "copy" -> clipboard.setText(AnnotatedString(state.url))
                    "share" -> {
                        val send = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, state.url)
                        context.startActivity(Intent.createChooser(send, "Share page"))
                    }
                    "download" -> state.download = state.url
                    "mirror" -> mirror()
                    "signin" -> if (demo) requestSignIn(true) else {
                        navigate(state.url)
                        explicitSignIn = attempts
                    }
                    else -> state.panel = choice
                }
            }
            // A replacement renderer must dismiss old menus, even on the same tab.
            key(web) {
                BrowserBar(
                    state, canSignIn, { history(-1) }, { history(1) }, ::reload,
                    pages = { direction ->
                        val held = web?.takeIf { browserLease.isCurrent(it) }?.copyBackForwardList()
                        if (held == null) emptyList() else {
                            browserHistoryPages(direction, held.size, held.currentIndex) { index ->
                                held.getItemAtIndex(index)?.let { item ->
                                    BrowserHistoryPage(index, item.title.orEmpty(), item.url.orEmpty())
                                }
                            }
                        }
                    },
                    visit = { visit(it.index, it.url) },
                    choose = ::choose,
                )
            }
        }
        if (state.panel == "history") {
            // copyBackForwardList is already an immutable snapshot. Keep it for this dialog
            // only, and resolve a relative move from the live cursor when a page is chosen.
            val held = remember(web) { web?.takeIf(browserLease::isCurrent)?.copyBackForwardList() }
            val closeHistory = remember(state) { { state.panel = null } }
            val choose = rememberMenuAction<Int> { offset ->
                closeHistory()
                if (held != null) {
                    val index = held.currentIndex + offset
                    if (index in 0 until held.size) visit(index, held.getItemAtIndex(index)?.url)
                }
            }
            BrowserHistory(held, closeHistory, choose)
        }
        BrowserPreviewConsent(
            target = previewPending,
            macName = macName,
            cancel = {
                previewPending = null
                state.error = BrowserProblem.MacOnly
            },
            allow = { target -> previewPending = null; previewApproved = target },
            mirror = { previewPending = null; mirror() },
        )
        if (signInPrompt || consent.waiting) {
            BrowserSignInDialog(macName, BrowserUrlPolicy.label(initialUrl)) { answer ->
                if (demo) requestSignIn(false) else consent.answer(answer)
            }
        }
        state.download?.let { url ->
            BrowserDownloadDialog(url, demo) { state.download = null }
        }
    }
}


private fun browserActions(
    state: BrowserState,
    context: android.content.Context,
    clipboard: androidx.compose.ui.platform.ClipboardManager,
    reload: () -> Unit,
) = buildList<Pair<String, () -> Unit>> {
    if (BrowserUrlPolicy.isAllowed(state.url)) {
        add(context.getString(R.string.ios_agentchat_mobile_agentchat_menu_copylink) to { clipboard.setText(AnnotatedString(state.url)) })
        add("Open in Browser" to {
            try {
                val target = Intent(Intent.ACTION_VIEW, Uri.parse(state.url)).addCategory(Intent.CATEGORY_BROWSABLE)
                context.startActivity(target)
            } catch (_: ActivityNotFoundException) {
                Toast.makeText(context, "No browser is available.", Toast.LENGTH_SHORT).show()
            }
        })
    }
    if (state.error?.retryable != false) add((if (state.progress in 1..99) "Stop" else "Reload") to reload)
    if (state.error == null) add("Find…" to { state.panel = "find" })
}

@Composable
private fun BrowserPreviewConsent(
    target: String?,
    macName: String,
    cancel: () -> Unit,
    allow: (String) -> Unit,
    mirror: () -> Unit,
) {
    if (target == null) return
    val port = remember(target) { BrowserPreview.parse(target)?.port }
    AlertDialog(
        onDismissRequest = cancel,
        title = { Text("Preview this page from $macName?") },
        text = {
            Text("Read the page, styles, images and fonts from port $port on this Mac. Scripts stay off. Mirror from Mac for an interactive page.")
        },
        confirmButton = {
            Column {
                TextButton({ allow(target) }) { Text("Preview") }
                TextButton(mirror) { Text("Mirror from Mac") }
            }
        },
        dismissButton = { TextButton(cancel) { Text(stringResource(R.string.ios_settings_mobile_signout_confirm_cancel)) } },
    )
}
