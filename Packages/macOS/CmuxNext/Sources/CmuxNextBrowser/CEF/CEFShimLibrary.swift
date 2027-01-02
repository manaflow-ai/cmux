import Darwin
import Foundation

/// The C ABI of `libcmux_cef_shim.dylib`, resolved with `dlsym`.
///
/// Mirrors `Sources/CmuxNextBrowser/CEF/Shim/cmux_cef_shim.h`; the shim must
/// have the same ABI identity (`CEFShimABI`). The shim
/// is loaded only when the first CEF tab is created, so a session without CEF
/// tabs never maps the shim or the 367 MiB Chromium framework, and SwiftPM
/// builds need no CEF headers.
/// Immutable C function pointers: safe to hand from the loading thread to the
/// main thread.
nonisolated struct CEFShimLibrary: @unchecked Sendable {
    typealias ScheduleFn = @convention(c) (UnsafeMutableRawPointer?, Int64) -> Void
    typealias EventFn = @convention(c) (
        UnsafeMutableRawPointer?, Int32, Int32, Int32, Int64, Int64,
        UnsafePointer<CChar>?, UnsafePointer<CChar>?
    ) -> Void
    typealias KeyFn = @convention(c) (UnsafeMutableRawPointer?, Int32, UnsafeMutableRawPointer?) -> Int32
    /// `cmux_shim_window_request_fn`: ctx, kind, disposition, source,
    /// has_bounds, x, y, width, height, user gesture, url, profile path ->
    /// anchor browser.
    typealias WindowRequestFn = @convention(c) (
        UnsafeMutableRawPointer?, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32,
        UnsafePointer<CChar>?, UnsafePointer<CChar>?
    ) -> Int32
    /// `cmux_shim_focus_request_fn`: ctx, browser, source -> 1 allow.
    typealias FocusRequestFn = @convention(c) (UnsafeMutableRawPointer?, Int32, Int32) -> Int32
    typealias PageBlockedFn = @convention(c) (UnsafeMutableRawPointer?, Int32, UnsafePointer<CChar>?) -> Int32

    let abiIDFn: @convention(c) () -> UnsafePointer<CChar>?
    let load: @convention(c) (UnsafePointer<CChar>?, UnsafeMutablePointer<CChar>?, Int) -> Int32
    let forkAPIVersion: @convention(c) () -> Int32
    let prepareApplication: @convention(c) () -> Int32
    let setExtensionDeveloperMode: @convention(c) (Int32) -> Void
    /// Chromium's default search provider in every profile (`CEFDefaultSearch`).
    let setDefaultSearch: @convention(c) (UnsafePointer<CChar>?) -> Void
    /// The managed preference domain Chromium reads Chrome policies from (`CEFRuntime.chromePolicyIDSetting`).
    let setChromePolicyID: @convention(c) (UnsafePointer<CChar>?) -> Void
    /// The folder of downloaded Chromium locale paks, read before the framework's (`ChromiumLocalePaks`).
    let setLocalesDir: @convention(c) (UnsafePointer<CChar>?) -> Void
    /// cmux's own Safe Storage keychain item (`CEFKeychainItem`) and DBSC access group (`CEFShimDBSC`).
    let setKeychainItem: (@convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32)?; let dbsc: CEFShimDBSC
    let setBackgroundColor: @convention(c) (UInt32) -> Void
    let browserSetBackgroundColor: @convention(c) (Int32, UInt32) -> Int32
    /// A see-through page (fork API 17, `CEFTab.pageSeeThrough`); 0 when the fork lacks it.
    let tabSetTransparentBackground: @convention(c) (Int32, Int32) -> Int32
    /// `cmux_shim_set_file_dialogs`: 1 sends page file choosers to the host (`CMUX_SHIM_FILE_DIALOG`).
    let setFileDialogs: @convention(c) (Int32) -> Void
    /// `cmux_shim_browser_set_file_dialogs(browser, on)`: 1 sends that browser's choosers to the host.
    let browserSetFileDialogs: @convention(c) (Int32, Int32) -> Void
    /// `cmux_shim_file_dialog_answer(dialog, multiple, paths)`: newline-separated absolute paths; nil or "" cancels.
    let fileDialogAnswer: @convention(c) (Int32, Int32, UnsafePointer<CChar>?) -> Int32
    /// `cmux_shim_set_js_dialogs`: 1 sends a page's alert, confirm and prompt to the host (`CEFShimEvent.jsDialog`).
    let setJSDialogs: @convention(c) (Int32) -> Void
    /// `cmux_shim_js_dialog_reply(token, accept, text)`: 1 when the question was still waiting.
    let jsDialogReply: @convention(c) (Int32, Int32, UnsafePointer<CChar>?) -> Int32
    /// Fork API 26: `cmux_shim_browser_set_layer_hosting` (the page's CAContextID, 0 when off).
    let browserSetLayerHosting: @convention(c) (Int32, Int32) -> UInt32
    /// Fork API 27: `cmux_shim_browser_set_resize_sync` (deadline in ms, 0 never holds the commit).
    let browserSetResizeSync: @convention(c) (Int32, Int32) -> Int32
    /// Fork API 32: `cmux_shim_browser_resize_fence(browser, port, timeout ms, done, context)` (1 when the fork took
    /// the fence); nil in an older shim.
    let browserResizeFence: (@convention(c) (Int32, UInt32, Int32,
                                             (@convention(c) (UnsafeMutableRawPointer?, Int32) -> Void)?,
                                             UnsafeMutableRawPointer?) -> Int32)?
    /// Fork API 30: `cmux_shim_browser_set_detached_hosting` (1 when the fork took it); nil in an older shim.
    let browserSetDetachedHosting: (@convention(c) (Int32, Int32) -> Int32)?
    /// Fork API 30: `cmux_shim_browser_set_embedder_active` (1 when the fork took it); nil in an older shim.
    let browserSetEmbedderActive: (@convention(c) (Int32, Int32) -> Int32)?
    /// Fork API 35: `cmux_shim_browser_set_draw_on_input` (1 when the fork took it); nil in an older shim
    /// (`CEFDrawOnInput`).
    let browserSetDrawOnInput: (@convention(c) (Int32, Int32) -> Int32)?
    /// Fork API 35: `cmux_shim_draw_on_input_key_frames` (frames that mode drew for a key on this page,
    /// -1 without the call); nil in an older shim. Proves the mode is live, not inert (`CEFDrawOnInput`).
    let drawOnInputKeyFrames: (@convention(c) (Int32) -> Int32)?
    /// Fork API 39, in-tree pages (``CEFInTreeCalls``): nil in an older shim.
    let browserSetInTreeHosting: (@convention(c) (Int32, UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer?)?
    let browserInTreeContentView: (@convention(c) (Int32) -> UnsafeMutableRawPointer?)?
    let browserInTreeWidgetDrawing: (@convention(c) (Int32) -> Int32)?
    /// Fork API 40, an in-tree page's frame at its new size now (``CEFInTreeCalls/drawNow``): nil in an older shim.
    let browserInTreeDrawNow: (@convention(c) (Int32) -> Int32)?
    let initialize: @convention(c) (
        UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?,
        UnsafePointer<CChar>?, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?,
        UnsafePointer<UnsafePointer<CChar>?>?,
        UnsafeMutableRawPointer?, ScheduleFn?, EventFn?, KeyFn?
    ) -> Int32
    let doWork: @convention(c) () -> Void

    let createWindow: @convention(c) (Int32, UnsafeMutableRawPointer?, Int32, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32
    let tabAdd: @convention(c) (Int32, UnsafePointer<CChar>?, Int32, Int32) -> Int32
    let tabDuplicate: @convention(c) (Int32, Int32, Int32) -> Int32
    let tabActivate: @convention(c) (Int32) -> Int32
    let tabNavigationEntries: @convention(c) (Int32) -> UnsafeMutablePointer<CChar>?
    let tabGoToEntry: @convention(c) (Int32, Int32) -> Int32
    let tabWindowID: @convention(c) (Int32) -> Int32
    let tabUpdateVisibility: (@convention(c) (Int32) -> Int32)?

    let loadURL: @convention(c) (Int32, UnsafePointer<CChar>?) -> Void
    let goBack: @convention(c) (Int32) -> Void
    let goForward: @convention(c) (Int32) -> Void
    let reload: @convention(c) (Int32) -> Void
    let reloadIgnoreCache: @convention(c) (Int32) -> Void
    let stop: @convention(c) (Int32) -> Void
    let setFocus: @convention(c) (Int32, Int32) -> Void
    let setZoomLevel: @convention(c) (Int32, Double) -> Void
    /// `CefBrowserHost::SetAudioMuted`: browser, 1 muted or 0; nil in a shim that has none.
    let setAudioMuted: (@convention(c) (Int32, Int32) -> Void)?
    /// Chromium's page accessibility on (1) or off (0) (`CEFAccessibility`).
    let setAccessibility: @convention(c) (Int32, Int32) -> Void
    /// Chromium's print preview over the page; 0 when the browser is gone.
    let printPage: @convention(c) (Int32) -> Int32
    /// `cmux_shim_page_command` (`cmux_shim_page_command_t`): nil on a shim without it.
    let pageCommand: (@convention(c) (Int32, Int32) -> Int32)?
    let find: @convention(c) (Int32, Int32, UnsafePointer<CChar>?, Int32, Int32, Int32) -> Void
    let stopFinding: @convention(c) (Int32, Int32) -> Void
    let close: @convention(c) (Int32) -> Void
    /// A person's close: 1 closes now, 0 runs beforeunload first (`CEFTab+UserClose`).
    let tryClose: @convention(c) (Int32) -> Int32
    /// Answers BEFORE_UNLOAD_DIALOG (token, 1 = Leave).
    let beforeUnloadReply: @convention(c) (Int32, Int32) -> Int32
    let devToolsCall: @convention(c) (Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32
    /// `cmux_shim_page_call`: a page push as a process message to the renderer, no DevTools envelope (nil on a shim
    /// without it).
    let pageCall: (@convention(c) (Int32, UnsafePointer<CChar>?, UnsafeRawPointer?, Int) -> Int32)?
    /// Raw DevTools protocol (`CEFDevToolsRawMessage`): watch a browser's
    /// events, send a message with an id from 2^30 (1 sent, 0 gone, -1 refused).
    let devToolsWatchEvents: @convention(c) (Int32, Int32) -> Void
    let devToolsSend: @convention(c) (Int32, UnsafePointer<CChar>?) -> Int32

    /// `cmux_shim_devtools_command_t`.
    enum DevToolsCommand {
        static let show: Int32 = 1
        static let console: Int32 = 2
        static let inspect: Int32 = 3
        static let close: Int32 = 5
    }

    let devToolsSetKeyHandler: @convention(c) (KeyFn?) -> Void
    /// Key downs the page left unhandled (`cmux_shim_set_unhandled_key_handler`).
    let setUnhandledKeyHandler: @convention(c) (KeyFn?) -> Void
    let devToolsSetPlacement: @convention(c) (Int32, UnsafeMutableRawPointer?, Int32, Int32, Int32, Int32) -> Void
    /// The background the next DevTools starts with (`cmux_shim_devtools_set_background`).
    let devToolsSetBackground: @convention(c) (Int32, UInt32) -> Void
    let devToolsCommand: @convention(c) (Int32, Int32, Int32, Int32) -> Int32
    /// The host's dock side into the DevTools frontend's own setting (`cmux_shim_devtools_set_frontend_dock_side`).
    let devToolsSetFrontendDockSide: @convention(c) (Int32, Int32) -> Int32
    let devToolsBrowser: @convention(c) (Int32) -> Int32
    let devToolsSetFocus: @convention(c) (Int32, Int32) -> Void
    /// Opens DevTools on one frontend panel (`network`, `timeline`); 0 when gone or invalid.
    let devToolsShowPanel: @convention(c) (Int32, UnsafePointer<CChar>?) -> Int32

    let extActions: @convention(c) (Int32, Int32) -> UnsafeMutablePointer<CChar>?
    let extActionRun: @convention(c) (Int32, UnsafePointer<CChar>?, Int32, Int32) -> Int32
    let extActionHidePopup: @convention(c) (Int32, UnsafePointer<CChar>?) -> Void
    let extActionContextMenu: @convention(c) (Int32, UnsafePointer<CChar>?, Int32, Int32) -> Void
    let free: @convention(c) (UnsafeMutablePointer<CChar>?) -> Void
    let tabNavigationState: @convention(c) (Int32) -> UnsafeMutablePointer<CChar>?
    let tabRestoreNavigation: @convention(c) (Int32, UnsafePointer<CChar>?) -> Int32
    let navigationRestoreSupported: @convention(c) () -> Int32
    // Fork API v3 (the shim returns 0/NULL on older forks).
    let extList: @convention(c) (Int32) -> UnsafeMutablePointer<CChar>?
    let extSetEnabled: @convention(c) (Int32, UnsafePointer<CChar>?, Int32) -> Int32
    let extUninstall: @convention(c) (Int32, UnsafePointer<CChar>?) -> Int32
    let extReload: @convention(c) (Int32, UnsafePointer<CChar>?) -> Int32
    let extMovePinned: @convention(c) (Int32, UnsafePointer<CChar>?, Int32) -> Int32
    let extSetPinned: @convention(c) (Int32, UnsafePointer<CChar>?, Int32) -> Int32
    let extOpenOptions: @convention(c) (Int32, UnsafePointer<CChar>?) -> Int32
    let extLoadUnpacked: @convention(c) (Int32, UnsafePointer<CChar>?) -> Int32
    let extCommands: @convention(c) (Int32) -> UnsafeMutablePointer<CChar>?
    let extCommandRun: @convention(c) (Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32
    let tabMoveToWindow: @convention(c) (Int32, Int32, Int32) -> Int32
    let contextMenuDone: @convention(c) (Int32, Int32, Int32) -> Void
    /// Answers a renderer hang: 0 waits, 1 ends the renderer.
    let unresponsiveReply: @convention(c) (Int32, Int32) -> Int32

    let closeAll: @convention(c) () -> Void
    let liveBrowserCount: @convention(c) () -> Int32
    let windowCount: @convention(c) () -> Int32
    let shutdown: @convention(c) () -> Void
    /// Quit: commits every profile's cookie store before CefShutdown; REPLY answers (reply id).
    let flushCookieStores: @convention(c) (Int32) -> Int32
    /// Chromium never shows a window of its own (fork API 8; no-op before).
    let setWindowRequestHandler: @convention(c) (WindowRequestFn?) -> Void
    /// Chromium's own focus requests go through cmux (`CefFocusHandler`).
    let setFocusRequestHandler: @convention(c) (FocusRequestFn?) -> Void
    /// The organization's locks (`CEFRuntime+ManagedLocks.swift`): pages it blocks, and no Proceed past a certificate warning.
    let setPageBlockedHandler: @convention(c) (PageBlockedFn?) -> Void
    let setCertificateBypassRefused: @convention(c) (Int32) -> Void
    /// Browsers Chromium created outside cmux (fork API 8; -1 before).
    let foreignBrowserCount: @convention(c) () -> Int32
    /// Downloads (`CEFDownloads`): start one with a tab's context, answer
    /// DOWNLOAD_STARTED with a path ("" cancels), cancel/pause/resume.
    let downloadURL: @convention(c) (Int32, UnsafePointer<CChar>?) -> Int32
    let downloadContinue: @convention(c) (Int32, UnsafePointer<CChar>?) -> Int32
    let downloadControl: @convention(c) (Int32, Int32) -> Int32
    /// Answers PERMISSION_PROMPT: 1 allow, 2 deny, else no answer.
    let permissionContinue: @convention(c) (Int32, Int32) -> Int32
    /// Answers AUTH_PROMPT: a user and password, or nil user to cancel.
    let authContinue: @convention(c) (Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32
    /// Pages' screen shares in the Screen Sharing helper (`CEFShimCapture`, `CEFPageCapture`).
    let capture: CEFShimCapture

    // Page Info site state (ABI 3).
    let contentSetting: @convention(c) (Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32
    let setContentSetting: @convention(c) (Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?, Int32) -> Int32
    let visitCookies: @convention(c) (Int32, Int32) -> Int32
    let deleteCookies: @convention(c) (Int32, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32
    /// A tab's favicon through its own request context (``CEFRuntime/favicon(_:url:maxPixels:)``).
    let downloadFavicon: @convention(c) (Int32, Int32, UnsafePointer<CChar>?, Int32) -> Int32
    /// An https GET with the tab's profile cookies (``CEFRuntime/profileFetch(_:url:maxBytes:)``); nil in older shims.
    let profileFetch: (@convention(c) (Int32, Int32, UnsafePointer<CChar>?, Int32) -> Int32)?
    /// Browser import: cookies into a profile's request context.
    let importCookies: @convention(c) (UnsafePointer<CChar>?, Int32, UnsafePointer<CChar>?) -> Int32
    let clearCookies: @convention(c) (UnsafePointer<CChar>?, Int32, Int64) -> Int32
    /// Browser import: saved passwords into a profile's password store
    /// (entries as raw `cmux_shim_password_entry` rows, see CEFRuntime+PasswordImport).
    let importPasswords: @convention(c) (UnsafePointer<CChar>?, Int32, UnsafeRawPointer?, Int32) -> Int32
    let passwordEntrySize: @convention(c) () -> Int32
    let passwordImportAvailable: @convention(c) () -> Int32
    let replacePasswords: @convention(c) (UnsafePointer<CChar>?, Int32, UnsafeRawPointer?, Int32) -> Int32
    let passwordReplaceAvailable: @convention(c) () -> Int32
    let passwordPromptAnswer: @convention(c) (Int32, Int32, UnsafePointer<CChar>?) -> Int32
    let setPasswordGenerationEnabled: @convention(c) (Int32) -> Int32
    /// Password filling on or off in one tab (off while an agent drives it).
    let setPasswordFill: @convention(c) (Int32, Int32) -> Int32
    /// WebAuthn refused (1) or allowed (0) in one tab (refused while an agent drives it; fork API 23).
    let setWebAuthnMode: @convention(c) (Int32, Int32) -> Int32
    /// Later visits of one tab recorded as an agent's (1) or the person's (0) (fork API 37; ``CEFTab/applyHistoryActor()``).
    let setHistoryActor: @convention(c) (Int32, Int32) -> Int32
    /// Profile (Touch ID) passkeys, metadata only (fork API 18; see CEFRuntime+Passkeys).
    let passkeysAvailable: @convention(c) () -> Int32
    let passkeysList: @convention(c) (UnsafePointer<CChar>?, Int32) -> Int32
    let passkeyDelete: @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?, Int32) -> Int32
    /// Password manager core (fork API 18; see CEFEngine+Passwords). The reveal callback gets
    /// the bytes in a shim buffer that is zeroed after it returns.
    typealias PasswordRevealCallback = @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, Int) -> Void
    let passwordCoreAvailable: @convention(c) () -> Int32
    let passwordList: @convention(c) (UnsafePointer<CChar>?, Int32) -> Int32
    let passwordRemove: @convention(c) (UnsafePointer<CChar>?, UnsafePointer<UnsafePointer<CChar>?>?, Int32, Int32) -> Int32
    let passwordExceptionRemove: @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?, Int32) -> Int32
    let passwordSetUsername: @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?, Int32) -> Int32
    let passwordReveal: @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?, PasswordRevealCallback?, UnsafeMutableRawPointer?) -> Int32
    let passwordExport: @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?, Int32) -> Int32
    let sslStatus: @convention(c) (Int32) -> UnsafeMutablePointer<CChar>?
    /// Clears the profile's certificate error decisions and connections.
    let clearCertificateExceptions: @convention(c) (Int32, Int32) -> Int32
    /// Answers the browser's next certificate error `code` on `host`:
    /// continue (0), or let Chromium's own interstitial decide (1); 0 when
    /// the browser is gone.
    let certificateProceed: @convention(c) (Int32, UnsafePointer<CChar>?, Int32, Int32) -> Int32
    let freeOwned: @convention(c) (UnsafeMutablePointer<CChar>?) -> Void
    /// Distinct renderer client ids hosting the tab's frames.
    let rendererClientIDs: @convention(c) (Int32, UnsafeMutablePointer<Int32>?, Int32) -> Int32

    // Renderer paths that keep a tab off DevTools (fork API 29, `CEFForkFeatures.rendererPaths`), so
    // same-site tabs can share a renderer as in Chrome. Optional: a shim built before them lacks the
    // exports and still loads; `CEFForkFeatures` uses them only when all are there and the fork's API
    // is 29 or later.
    /// A document-start script for every browser: world ("" page), source, all frames, run now.
    let addDocumentScript: (@convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?, Int32, Int32) -> Int32)?
    /// `cmuxPost(channel, string)` in an isolated world: world, channel. Posts come as PAGE_MESSAGE.
    let addPageChannel: (@convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32)?
    /// Runs a script in the main frame: browser, token, world, script, user gesture. EVALUATE_RESULT answers.
    let tabEvaluate: (@convention(c) (Int32, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?, Int32) -> Int32)?
    /// `WebContents::SetPageFrozen`: browser, frozen; 0 when the browser is gone or (freezing) visible.
    let tabSetFrozen: (@convention(c) (Int32, Int32) -> Int32)?
    /// `CefBrowserHost::SendMouseClickEvent` down and up: browser, x, y (view points), button, modifiers, clicks.
    let tabSendClick: (@convention(c) (Int32, Double, Double, Int32, Int32, Int32) -> Int32)?
    /// The page's `prefers-color-scheme` (WebPreferences preferred_color_scheme): browser, 1 light, 2 dark.
    let tabSetColorScheme: (@convention(c) (Int32, Int32) -> Int32)?

    /// Every renderer-path export is there (`CEFForkFeatures`).
    var hasRendererPaths: Bool {
        addDocumentScript != nil && addPageChannel != nil && tabEvaluate != nil && tabSetFrozen != nil && tabSendClick != nil
            && tabSetColorScheme != nil
    }

    // Remote localhost (plans/cmux-next/remote-localhost.md).
    let setContextProxy: @convention(c) (UnsafePointer<CChar>?, Int32) -> Int32
    let contextProxyState: @convention(c) (UnsafePointer<CChar>?) -> Int32
    let setContextProxyServer: @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32
    let releaseContext: @convention(c) (UnsafePointer<CChar>?) -> Void
    let setNavigationGuard: @convention(c) (Int32, Int32) -> Void
    /// A sign-in tab's callback: scheme, https host, https path (all empty clears).
    let setAuthCallback: @convention(c) (Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Void

    // Allowlisted boolean profile preferences (password and autofill settings).
    /// JSON {"value", "modifiable"}, freed with `freeOwned`; NULL for an
    /// unknown profile or a name not allowed.
    let prefGet: @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?
    /// 1 set, 0 not modifiable or not allowed, -1 refused.
    let prefSetBool: @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?, Int32) -> Int32
    let prefWatch: @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?, Int32) -> Int32
    /// The chrome.bookmarks bridge: profile cache path, tree JSON; 1, 0 not loaded, -1 refused.
    let bookmarksSync: @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32
    /// cmux-page://<id>/ from a folder: id, resource root, CSP (NULL = default).
    let pageSchemeAdd: @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32
    /// The same for reserved (`cmux.`) ids only: the first-party path (`CEFPageSchemes`).
    let pageSchemeAddFirstParty: @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32
    /// The same with the page's dynamic prefixes (newline-separated), which the page host answers,
    /// and the file `/` serves (NULL = index.html).
    let pageSchemeAddFirstPartyDynamic: @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?,
                                                        UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32
    /// Answers a PAGE_RESOURCE request: token, status, MIME, body, length; 1 when it was waiting.
    let pageResourceRespond: @convention(c) (Int32, Int32, UnsafePointer<CChar>?, UnsafeRawPointer?, Int) -> Int32
    /// The same for a byte range: token, status, MIME, `Content-Range` and `Accept-Ranges` lines, body, length.
    let pageResourceRespondRanged: @convention(c) (Int32, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?,
                                                   UnsafeRawPointer?, Int) -> Int32
    /// The same with the answer's CSP: token, status, MIME, range lines, CSP, body, length (nil in an
    /// older shim, whose answers always carry the page's own CSP).
    let pageResourceRespondPage: (@convention(c) (Int32, Int32, UnsafePointer<CChar>?, UnsafePointer<CChar>?,
                                                  UnsafePointer<CChar>?, UnsafeRawPointer?, Int) -> Int32)?
    /// Sends every first-party page request to the page host (1) or serves page folders (0): the live
    /// web loop. Nil in an older shim, which always serves the folders.
    let pageSchemeSetLive: (@convention(c) (Int32) -> Void)?
    /// Names the browser whose agent chat document gets a renderer of its own on its next load
    /// (`CEFOwnChatRenderer`); 0 for none. Nil in an older shim, where every chat shares one renderer.
    let pageOwnRenderer: (@convention(c) (Int32) -> Void)?

    // Extension UI the app draws (fork API 12; no-ops and 0/NULL before).
    let setNewTabPageURL: @convention(c) (UnsafePointer<CChar>?) -> Void
    let addNativeMessagingDir: @convention(c) (UnsafePointer<CChar>?, Int32) -> Int32
    let installPromptReply: @convention(c) (Int32, Int32) -> Int32
    let omniboxKeywords: @convention(c) (Int32) -> UnsafeMutablePointer<CChar>?
    let omniboxInput: @convention(c) (Int32, UnsafePointer<CChar>?, Int32, UnsafePointer<CChar>?, Int32) -> Int32
    /// Omnibox preloading (fork API 33; -1 on older forks): `cmux_shim_omnibox_preload_*`.
    let omniboxPreloadTextChanged: @convention(c) (Int32, UnsafePointer<CChar>?, UnsafePointer<UnsafePointer<CChar>?>?,
                                                   UnsafePointer<Int32>?, Int32, UnsafeMutablePointer<Double>?) -> Int32
    let omniboxPreloadOpened: @convention(c) (Int32, UnsafePointer<CChar>?, Int32) -> Int32
    let setOmniboxPrerender: @convention(c) (Int32) -> Void
    // Popup windows (fork API 11): exposed for the popup panel; not enabled yet.
    let setPopupWindowsEnabled: @convention(c) (Int32) -> Void
    let popupWindowBounds: @convention(c) (Int32, UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>?,
                                           UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>?) -> Int32
    let popupWindowAttach: @convention(c) (Int32, UnsafeMutableRawPointer?, Int32, Int32) -> Int32
    // DevTools device mode (fork API 24).
    let devToolsInspectedBounds: @convention(c) (Int32, UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>?,
                                                 UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>?) -> Int32
    // Side panel header (fork API 13).
    let sidePanelState: @convention(c) (Int32) -> UnsafeMutablePointer<CChar>?
    let sidePanelPress: @convention(c) (Int32, UnsafePointer<CChar>?) -> Int32

    enum LoadError: Error, Equatable {
        case open(String)
        case missingSymbol(String)
        /// Identities are SHA-256 hex strings of the header (`CEFShimABI`).
        case abiMismatch(expected: String, found: String)
    }

    /// Checks the shim's identity against the header this code was built with.
    static func checkABI(expected: String?, found: String?) throws(LoadError) {
        guard let expected, let found, expected == found else {
            throw .abiMismatch(expected: expected ?? "missing", found: found ?? "missing")
        }
    }

    /// Opens the shim at `url`, resolves every symbol and checks that its ABI
    /// identity is `expected` (`CEFShimABI.bundledIdentity()`).
    static func open(_ url: URL, expected: String?) throws(LoadError) -> CEFShimLibrary {
        // concurrency-allow: the library-load thread (CEFRuntime.loadLibrary, Task.detached; the debug-window startBlocking path has no caller); the shim is a few MB, so the loader lock is held briefly
        guard let handle = dlopen(url.path, RTLD_NOW | RTLD_LOCAL) else {
            throw .open(String(cString: dlerror()))
        }
        let library = try CEFShimLibrary(Resolver { dlsym(handle, $0) })
        try checkABI(expected: expected, found: library.abiIDFn().map { String(cString: $0) })
        return library
    }

    /// The functions `symbol` gives by name, with no shim loaded (a test's spy shim).
    static func resolving(_ symbol: @escaping (String) -> UnsafeMutableRawPointer?) throws(LoadError) -> CEFShimLibrary {
        try CEFShimLibrary(Resolver(symbol: symbol))
    }

    private init(_ r: Resolver) throws(LoadError) {
        abiIDFn = try r("cmux_shim_abi_id")
        load = try r("cmux_shim_load")
        forkAPIVersion = try r("cmux_shim_fork_api_version")
        prepareApplication = try r("cmux_shim_prepare_application")
        setExtensionDeveloperMode = try r("cmux_shim_set_extension_developer_mode")
        setDefaultSearch = try r("cmux_shim_set_default_search")
        setChromePolicyID = try r("cmux_shim_set_chrome_policy_id")
        setLocalesDir = try r("cmux_shim_set_locales_dir")
        setKeychainItem = r.optional("cmux_shim_set_keychain_item"); dbsc = CEFShimDBSC(r)
        setBackgroundColor = try r("cmux_shim_set_background_color")
        browserSetBackgroundColor = try r("cmux_shim_browser_set_background_color")
        tabSetTransparentBackground = try r("cmux_shim_tab_set_transparent_background")
        setFileDialogs = try r("cmux_shim_set_file_dialogs")
        browserSetFileDialogs = try r("cmux_shim_browser_set_file_dialogs")
        fileDialogAnswer = try r("cmux_shim_file_dialog_answer")
        setJSDialogs = try r("cmux_shim_set_js_dialogs")
        jsDialogReply = try r("cmux_shim_js_dialog_reply")
        browserSetLayerHosting = try r("cmux_shim_browser_set_layer_hosting")
        browserSetResizeSync = try r("cmux_shim_browser_set_resize_sync")
        browserResizeFence = r.optional("cmux_shim_browser_resize_fence")
        browserSetDetachedHosting = r.optional("cmux_shim_browser_set_detached_hosting")
        browserSetEmbedderActive = r.optional("cmux_shim_browser_set_embedder_active")
        browserSetDrawOnInput = r.optional("cmux_shim_browser_set_draw_on_input")
        drawOnInputKeyFrames = r.optional("cmux_shim_draw_on_input_key_frames")
        browserSetInTreeHosting = r.optional(CEFInTreeCalls.Symbol.setInTreeHosting)
        browserInTreeContentView = r.optional(CEFInTreeCalls.Symbol.contentView)
        browserInTreeWidgetDrawing = r.optional(CEFInTreeCalls.Symbol.widgetDrawing)
        browserInTreeDrawNow = r.optional(CEFInTreeCalls.Symbol.drawNow)
        initialize = try r("cmux_shim_initialize")
        doWork = try r("cmux_shim_do_work")
        createWindow = try r("cmux_shim_create_window")
        tabAdd = try r("cmux_shim_tab_add")
        tabDuplicate = try r("cmux_shim_tab_duplicate")
        tabActivate = try r("cmux_shim_tab_activate")
        tabNavigationEntries = try r("cmux_shim_tab_navigation_entries")
        tabGoToEntry = try r("cmux_shim_tab_go_to_entry")
        tabWindowID = try r("cmux_shim_tab_window_id")
        tabUpdateVisibility = r.optional("cmux_shim_tab_update_visibility")
        loadURL = try r("cmux_shim_load_url")
        goBack = try r("cmux_shim_go_back")
        goForward = try r("cmux_shim_go_forward")
        reload = try r("cmux_shim_reload")
        reloadIgnoreCache = try r("cmux_shim_reload_ignore_cache")
        stop = try r("cmux_shim_stop")
        setFocus = try r("cmux_shim_set_focus")
        setZoomLevel = try r("cmux_shim_set_zoom_level")
        setAudioMuted = r.optional("cmux_shim_set_audio_muted")
        pageCall = r.optional("cmux_shim_page_call")
        setAccessibility = try r("cmux_shim_set_accessibility")
        printPage = try r("cmux_shim_print")
        pageCommand = r.optional("cmux_shim_page_command")
        find = try r("cmux_shim_find")
        stopFinding = try r("cmux_shim_stop_finding")
        close = try r("cmux_shim_close")
        tryClose = try r("cmux_shim_try_close")
        beforeUnloadReply = try r("cmux_shim_before_unload_reply")
        devToolsCall = try r("cmux_shim_devtools_call")
        devToolsWatchEvents = try r("cmux_shim_devtools_watch_events")
        devToolsSend = try r("cmux_shim_devtools_send")
        devToolsSetKeyHandler = try r("cmux_shim_devtools_set_key_handler")
        setUnhandledKeyHandler = try r("cmux_shim_set_unhandled_key_handler")
        devToolsSetPlacement = try r("cmux_shim_devtools_set_placement")
        devToolsSetBackground = try r("cmux_shim_devtools_set_background")
        devToolsCommand = try r("cmux_shim_devtools_command")
        devToolsSetFrontendDockSide = try r("cmux_shim_devtools_set_frontend_dock_side")
        devToolsBrowser = try r("cmux_shim_devtools_browser")
        devToolsSetFocus = try r("cmux_shim_devtools_set_focus")
        devToolsShowPanel = try r("cmux_shim_devtools_show_panel")
        extActions = try r("cmux_shim_ext_actions")
        extActionRun = try r("cmux_shim_ext_action_run")
        extActionHidePopup = try r("cmux_shim_ext_action_hide_popup")
        extActionContextMenu = try r("cmux_shim_ext_action_context_menu")
        free = try r("cmux_shim_free")
        tabNavigationState = try r("cmux_shim_tab_navigation_state")
        tabRestoreNavigation = try r("cmux_shim_tab_restore_navigation")
        navigationRestoreSupported = try r("cmux_shim_navigation_restore_supported")
        extList = try r("cmux_shim_ext_list")
        extSetEnabled = try r("cmux_shim_ext_set_enabled")
        extUninstall = try r("cmux_shim_ext_uninstall")
        extReload = try r("cmux_shim_ext_reload")
        extMovePinned = try r("cmux_shim_ext_move_pinned")
        extSetPinned = try r("cmux_shim_ext_set_pinned")
        extOpenOptions = try r("cmux_shim_ext_open_options")
        extLoadUnpacked = try r("cmux_shim_ext_load_unpacked")
        extCommands = try r("cmux_shim_ext_commands")
        extCommandRun = try r("cmux_shim_ext_command_run")
        tabMoveToWindow = try r("cmux_shim_tab_move_to_window")
        contextMenuDone = try r("cmux_shim_context_menu_done")
        unresponsiveReply = try r("cmux_shim_unresponsive_reply")
        closeAll = try r("cmux_shim_close_all")
        liveBrowserCount = try r("cmux_shim_live_browser_count")
        windowCount = try r("cmux_shim_window_count")
        shutdown = try r("cmux_shim_shutdown")
        flushCookieStores = try r("cmux_shim_flush_cookie_stores")
        setWindowRequestHandler = try r("cmux_shim_set_window_request_handler")
        setFocusRequestHandler = try r("cmux_shim_set_focus_request_handler")
        setPageBlockedHandler = try r("cmux_shim_set_page_blocked_handler")
        setCertificateBypassRefused = try r("cmux_shim_set_certificate_bypass_refused")
        foreignBrowserCount = try r("cmux_shim_foreign_browser_count")
        downloadURL = try r("cmux_shim_download_url")
        downloadContinue = try r("cmux_shim_download_continue")
        downloadControl = try r("cmux_shim_download_control")
        permissionContinue = try r("cmux_shim_permission_continue")
        authContinue = try r("cmux_shim_auth_continue")
        capture = CEFShimCapture(r)
        contentSetting = try r("cmux_shim_content_setting")
        setContentSetting = try r("cmux_shim_set_content_setting")
        visitCookies = try r("cmux_shim_visit_cookies")
        deleteCookies = try r("cmux_shim_delete_cookies")
        downloadFavicon = try r("cmux_shim_download_favicon")
        profileFetch = r.optional("cmux_shim_profile_fetch")
        importCookies = try r("cmux_shim_import_cookies")
        clearCookies = try r("cmux_shim_clear_cookies")
        importPasswords = try r("cmux_shim_import_passwords")
        passwordEntrySize = try r("cmux_shim_password_entry_size")
        passwordImportAvailable = try r("cmux_shim_password_import_available")
        replacePasswords = try r("cmux_shim_replace_passwords")
        passwordReplaceAvailable = try r("cmux_shim_password_replace_available")
        passwordPromptAnswer = try r("cmux_shim_password_prompt_answer")
        setPasswordGenerationEnabled = try r("cmux_shim_set_password_generation_enabled")
        setPasswordFill = try r("cmux_shim_set_password_fill")
        setWebAuthnMode = try r("cmux_shim_tab_set_webauthn_mode")
        setHistoryActor = try r("cmux_shim_tab_set_history_actor")
        passkeysAvailable = try r("cmux_shim_passkeys_available")
        passkeysList = try r("cmux_shim_passkeys_list")
        passkeyDelete = try r("cmux_shim_passkey_delete")
        passwordCoreAvailable = try r("cmux_shim_password_core_available")
        passwordList = try r("cmux_shim_password_list")
        passwordRemove = try r("cmux_shim_password_remove")
        passwordExceptionRemove = try r("cmux_shim_password_exception_remove")
        passwordSetUsername = try r("cmux_shim_password_set_username")
        passwordReveal = try r("cmux_shim_password_reveal")
        passwordExport = try r("cmux_shim_password_export")
        sslStatus = try r("cmux_shim_ssl_status")
        clearCertificateExceptions = try r("cmux_shim_clear_certificate_exceptions")
        certificateProceed = try r("cmux_shim_certificate_proceed")
        freeOwned = try r("cmux_shim_free_owned")
        rendererClientIDs = try r("cmux_shim_renderer_client_ids")
        addDocumentScript = r.optional("cmux_shim_add_document_script")
        addPageChannel = r.optional("cmux_shim_add_page_channel")
        tabEvaluate = r.optional("cmux_shim_tab_evaluate")
        tabSetFrozen = r.optional("cmux_shim_tab_set_frozen")
        tabSendClick = r.optional("cmux_shim_tab_send_click")
        tabSetColorScheme = r.optional("cmux_shim_tab_set_color_scheme")
        setContextProxy = try r("cmux_shim_set_context_proxy")
        contextProxyState = try r("cmux_shim_context_proxy_state")
        setContextProxyServer = try r("cmux_shim_set_context_proxy_server")
        releaseContext = try r("cmux_shim_release_context")
        setNavigationGuard = try r("cmux_shim_set_navigation_guard")
        setAuthCallback = try r("cmux_shim_set_auth_callback")
        prefGet = try r("cmux_shim_pref_get")
        prefSetBool = try r("cmux_shim_pref_set_bool")
        prefWatch = try r("cmux_shim_pref_watch")
        bookmarksSync = try r("cmux_shim_bookmarks_sync")
        pageSchemeAdd = try r("cmux_shim_page_scheme_add")
        pageSchemeAddFirstParty = try r("cmux_shim_page_scheme_add_first_party")
        pageSchemeAddFirstPartyDynamic = try r("cmux_shim_page_scheme_add_first_party_dynamic")
        pageResourceRespond = try r("cmux_shim_page_resource_respond")
        pageResourceRespondRanged = try r("cmux_shim_page_resource_respond_ranged")
        pageResourceRespondPage = r.optional("cmux_shim_page_resource_respond_page")
        pageSchemeSetLive = r.optional("cmux_shim_page_scheme_set_live")
        pageOwnRenderer = r.optional("cmux_shim_page_own_renderer")
        setNewTabPageURL = try r("cmux_shim_set_new_tab_page_url")
        addNativeMessagingDir = try r("cmux_shim_add_native_messaging_dir")
        installPromptReply = try r("cmux_shim_install_prompt_reply")
        omniboxKeywords = try r("cmux_shim_omnibox_keywords")
        omniboxInput = try r("cmux_shim_omnibox_input")
        omniboxPreloadTextChanged = try r("cmux_shim_omnibox_preload_text_changed")
        omniboxPreloadOpened = try r("cmux_shim_omnibox_preload_opened")
        setOmniboxPrerender = try r("cmux_shim_set_omnibox_prerender")
        setPopupWindowsEnabled = try r("cmux_shim_set_popup_windows_enabled")
        popupWindowBounds = try r("cmux_shim_popup_window_bounds")
        popupWindowAttach = try r("cmux_shim_popup_window_attach")
        devToolsInspectedBounds = try r("cmux_shim_devtools_inspected_bounds")
        sidePanelState = try r("cmux_shim_side_panel_state")
        sidePanelPress = try r("cmux_shim_side_panel_press")
    }

    /// Returns a string the shim allocated itself (`cmux_shim_ssl_status`)
    /// and frees it.
    func takeOwnedString(_ pointer: UnsafeMutablePointer<CChar>?) -> String? {
        guard let pointer else { return nil }
        defer { freeOwned(pointer) }
        return String(cString: pointer)
    }

    /// Returns a fork string as Swift and frees it.
    func takeString(_ pointer: UnsafeMutablePointer<CChar>?) -> String? {
        guard let pointer else { return nil }
        defer { free(pointer) }
        return String(cString: pointer)
    }
}
