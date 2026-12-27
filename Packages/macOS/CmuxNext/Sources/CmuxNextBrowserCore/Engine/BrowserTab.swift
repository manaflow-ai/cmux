public import CmuxNextCompat
public import AppKit
public import Foundation
public import Observation

/// One live page. Engine-neutral: the chrome, the App layer, and automation
/// talk only to this protocol.
///
/// Conforming types are `@Observable`, so `state`, `favicon`, and
/// `pendingPrompts` can be tracked with Observation.
@MainActor
public protocol BrowserTab: AnyObject, Observable, Sendable {
    var id: BrowserTabID { get }
    var engineKind: BrowserEngineKind { get }
    var profileID: BrowserProfileID { get }
    var presentation: BrowserPresentation { get }

    /// The view to place in the pane. For `.childWindow` engines this is the
    /// placeholder the child window tracks.
    var contentView: NSView { get }

    var state: BrowserTabState { get }
    /// Observable load progress in `0...1`, tracked separately from `state` so
    /// high-frequency progress ticks do not wake observers of non-progress tab state.
    var loadProgress: Double { get }
    var favicon: NSImage? { get }
    /// Unanswered permission requests and JavaScript dialogs, oldest first.
    var pendingPrompts: [BrowserPrompt] { get }
    /// What the page shows for the link under the pointer (Chrome's status
    /// bubble text), observable; nil when the pointer is over no link. The
    /// chrome draws it at the bottom left of this tab's page area. Engines
    /// that report none keep the default, nil.
    var linkStatus: String? { get }

    var delegate: (any BrowserTabDelegate)? { get set }
    var keyRouter: (any BrowserKeyRouting)? { get set }

    func load(_ url: URL)
    func goBack()
    func goForward()
    func reload()
    func stop()

    /// Gives or removes keyboard focus from the page.
    func setFocused(_ focused: Bool)
    /// Shows or hides and pauses the page, synchronously, before returning.
    /// The App's content lifecycle is the only caller (one event per
    /// transition, in order); `.childWindow` engines hide their page window
    /// at once, which Chromium sees as the page becoming hidden.
    func setContentVisible(_ visible: Bool)

    /// Page pixels for hover previews and occlusion placeholders.
    func snapshot() async throws -> CGImage

    /// Page pixels for a tab thumbnail (hover card, drag image), taken each
    /// time a page leaves the screen. May trade fidelity for a cheaper
    /// capture than `snapshot()`; the default is `snapshot()`.
    func thumbnail() async throws -> CGImage

    /// ``thumbnail()`` asked of the engine in the caller's turn, so a picture asked for just before the page
    /// hides is of the shown page: Chromium cannot picture a hidden page, and refuses to. The default asks when
    /// the request is awaited (WebKit pictures a hidden page).
    func beginThumbnail() -> BrowserPictureRequest

    /// Whether a ``beginThumbnail()`` asked in the turn the page hides is answered after the hide. False for a
    /// Chromium page in cmux's own view tree (in-tree pages): a switch can hide, show and hide it again, after which
    /// the picture often waits for its next show, and until then Chromium keeps a page with a picture pending "hidden
    /// but painting" (its document hidden, its animation frames, timers and media running, hibernation's freeze mostly
    /// not taking). The default is true.
    var picturesAtHide: Bool { get }

    /// Evaluates a script and returns its completion value.
    /// - Parameters:
    ///   - world: The page's world or an isolated one.
    ///   - gesture: Whether the script acts as the person (``BrowserScriptGesture``); no default.
    func evaluate(_ script: String, world: BrowserScriptWorld, gesture: BrowserScriptGesture) async throws -> BrowserJSValue

    /// Highlights the next or previous match of `text`.
    func find(_ text: String, direction: BrowserFindDirection, caseSensitive: Bool) async -> BrowserFindResult
    /// Updates or steps the active find-in-page search (`findNext: false` keeps the nearest match).
    func find(_ text: String, direction: BrowserFindDirection, caseSensitive: Bool, findNext: Bool) async -> BrowserFindResult
    /// Called when an engine delivers a fresher final find count after an earlier superseded result already resolved.
    var onFindResult: ((BrowserFindResult) -> Void)? { get set }
    func clearFind()

    func setZoom(_ zoom: Double)

    /// Leaves in-pane content fullscreen, if active.
    func exitContentFullscreen()

    func showDevTools()

    /// The favicon at `url` fetched as this tab would (the default is the app's cookieless fetch).
    func fetchFavicon(_ url: URL) async -> NSImage?

    /// An agent is driving this tab (browser automation): saved passwords
    /// stop filling in it for the rest of its life, so a page script cannot
    /// read one after an automated click. Agents sign in only through the
    /// secure sign-in sheet (plans/cmux-next/browser.md, "Secure sign-in").
    func markAgentDriven()

    /// An agent only reads this page (a state, snapshot, text or screenshot call): it is agent-driven, as
    /// ``markAgentDriven()`` makes it (no saved password fills), but a read starts no passkey ceremony, so the
    /// page's WebAuthn stays as it is: a page the person took back keeps their passkeys (Chrome refuses only while
    /// its agent is in control). The default marks it as ``markAgentDriven()`` does.
    func markAgentReading()

    /// Whether `markAgentDriven` has run on this page.
    var isAgentDriven: Bool { get }

    /// The agent session that last drove this page (``noteAgentSession(_:)``); its visits record it (RFD 0125 D5).
    /// Nil when no agent session did, and for an engine that never marks a page agent-driven.
    var agentSessionID: String? { get }

    /// Agent session `session` drives this page now: the visits it loads from here on name it.
    func noteAgentSession(_ session: String)

    /// Runs a passkey hand-off's `trigger` with the page's WebAuthn handed to the person, who clicked the request (a
    /// Chromium tab an agent drove refuses WebAuthn otherwise). The default runs `trigger`: WebKit has no refusal.
    func handOverWebAuthn(during trigger: @Sendable () async throws -> Void) async throws

    /// True for an extension's own window (`chrome.windows.create`, a password manager's popout) that
    /// cmux shows over a pane: the extension made it, not the page cmux names as its opener, so no
    /// page script reaches it. The default is false (an engine without extension windows).
    var isExtensionWindow: Bool { get }

    /// The tab's profile allows Chromium's password filling: false while an
    /// extension is the profile's password manager or the person turned
    /// autofill off (`PasswordFillPolicy`, plans/cmux-next/passwords.md).
    func setPasswordFillAllowedByProfile(_ allowed: Bool)

    /// Runs `body` as an async function in the page world and returns what it resolves to
    /// (automation waits). The default wraps it for an engine whose `evaluate` awaits a promise.
    func evaluateAsync(_ body: String) async throws -> BrowserJSValue

    /// Pixels of the whole document, not only the viewport (automation screenshots). The default
    /// throws ``BrowserTabError/snapshotUnavailable``.
    func fullPageSnapshot() async throws -> CGImage

    /// Every cookie of the tab's profile (automation). The default throws `unsupported`.
    func cookies() async throws -> [BrowserCookie]

    /// Stores `cookie` in the tab's profile. The default throws `unsupported`.
    func setCookie(_ cookie: BrowserCookie) async throws

    /// Deletes the cookies with each one's name, domain and path. The default throws `unsupported`.
    func deleteCookies(_ cookies: [BrowserCookie]) async throws

    /// Tears the page down. Pending prompts are dismissed. Idempotent.
    func close()

    /// The zoom per site this tab's chrome follows (its engine's ``BrowserSharedStores``). The
    /// default is nil: the chrome keeps the tab's own zoom.
    var siteZoomLevels: SiteZoomLevels? { get }

    /// Persisted site chrome colors this tab reads and updates (its engine's ``BrowserSharedStores``).
    var siteChromeColors: SiteChromeColors? { get }

    /// Seeds a carried-over website chrome color (e.g. from hibernation wake or stand-in swap) before the new
    /// document paints, without marking the live document as freshly sampled.
    func seedPageChromeARGB(_ argb: UInt32)

    /// The shown page's own background, as the engine read it from the document (`pageBackdropARGB`): the ground its
    /// pane shows when it closes (``BrowserChromeView`` as `PaneGroundReporting`). The default is nil: the chrome's.
    var pageGround: CGColor? { get }

    /// The shown website's top chrome/theme color as opaque 0xAARRGGBB (sampled from the top edge, `<meta name="theme-color">`,
    /// or document background), observable so the omnibar row adapts to the website. Nil on New Tab/blank pages.
    var pageChromeARGB: UInt32? { get }

    /// The tab is a plain pane, not a page: its chrome never shows the address bar row (a Cloud machine's
    /// desktop, https://github.com/manaflow-ai/cmux/issues/66910). The default is false.
    var hidesToolbar: Bool { get }
    var hasMachineStore: Bool { get }
    var needsAgentRenderWindow: Bool { get }
    func scrollOnLoad(to y: Double)
}

extension BrowserTab {
    public var loadProgress: Double { state.progress }
    public func thumbnail() async throws -> CGImage { try await snapshot() }

    public func beginThumbnail() -> BrowserPictureRequest { BrowserPictureRequest { try await self.thumbnail() } }

    public var picturesAtHide: Bool { true }

    /// Engines without Chromium password autofill have nothing to withhold.
    /// The favicon at `url` as this tab fetches it: the app's cookieless fetch, unless the
    /// engine can fetch through the tab's own context (a Chromium tab, cx-d0d.8).
    public func fetchFavicon(_ url: URL) async -> NSImage? { nil }
    public var hasMachineStore: Bool { false }
    public var needsAgentRenderWindow: Bool { false }
    public func scrollOnLoad(to y: Double) {}

    public func markAgentDriven() {}
    public func markAgentReading() { markAgentDriven() }
    /// ``markAgentReading()`` when `reading`, else ``markAgentDriven()``.
    public func markAgent(reading: Bool) { if reading { markAgentReading() } else { markAgentDriven() } }
    /// ``markAgent(reading:)``, then ``noteAgentSession(_:)`` when `session` is known.
    public func markAgent(reading: Bool, session: String?) {
        markAgent(reading: reading)
        if let session { noteAgentSession(session) }
    }
    public var isAgentDriven: Bool { false }
    public var agentSessionID: String? { nil }
    public func noteAgentSession(_ session: String) {}
    public func handOverWebAuthn(during trigger: @Sendable () async throws -> Void) async throws { try await trigger() }
    public var isExtensionWindow: Bool { false }
    public var siteZoomLevels: SiteZoomLevels? { nil }
    public var siteChromeColors: SiteChromeColors? { nil }
    public func seedPageChromeARGB(_ argb: UInt32) {}
    public var pageGround: CGColor? { nil }
    public var pageChromeARGB: UInt32? { nil }
    public var hidesToolbar: Bool { false }
    public func setPasswordFillAllowedByProfile(_ allowed: Bool) {}

    public func find(_ text: String, direction: BrowserFindDirection, caseSensitive: Bool, findNext: Bool) async -> BrowserFindResult {
        await find(text, direction: direction, caseSensitive: caseSensitive)
    }

    public var onFindResult: ((BrowserFindResult) -> Void)? {
        get { nil }
        set {}
    }

    public func zoomIn() { setZoom(BrowserZoom.zoomIn(from: state.zoom)) }
    public func zoomOut() { setZoom(BrowserZoom.zoomOut(from: state.zoom)) }
    public func resetZoom() { setZoom(1) }

    /// An engine whose `evaluate` awaits a promise (Chromium) runs the body as an async function.
    /// Automation waits: an agent's call.
    public func evaluateAsync(_ body: String) async throws -> BrowserJSValue {
        try await evaluate("(async () => {\n\(body)\n})()", world: .page, gesture: .agent)
    }

    public func fullPageSnapshot() async throws -> CGImage {
        throw BrowserTabError.snapshotUnavailable
    }

    public func cookies() async throws -> [BrowserCookie] {
        throw BrowserTabError.unsupported("cookies")
    }

    public func setCookie(_ cookie: BrowserCookie) async throws {
        throw BrowserTabError.unsupported("cookies")
    }

    public func deleteCookies(_ cookies: [BrowserCookie]) async throws {
        throw BrowserTabError.unsupported("cookies")
    }
}
