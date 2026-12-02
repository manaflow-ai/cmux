import Foundation

/// Gives the agent chat the person types in a renderer of its own; every other chat keeps sharing one.
///
/// Every agent chat is `cmux-page://cmux.agent/`, and the fork runs one renderer per site for cmux pages
/// (`CEFSwitches.processPerSitePageSchemes`, a memory decision: 100 chats held 107 renderers and 17.5 GB
/// before). A key typed in one chat then waited on that renderer's main thread behind every other chat's
/// stream work: key to the page's listener p95 31-37 ms on cmux20-bench while the app's main thread was
/// mostly idle.
///
/// The most recently focused agent chat is named to the shim (`cmux_shim_page_own_renderer`), which answers
/// that browser's chat document with `Cross-Origin-Opener-Policy: same-origin` and
/// `Cross-Origin-Embedder-Policy: credentialless` (`OwnRendererHeaders`, cmux_page_path.h). Chromium keys a
/// site's one renderer by the whole site info, which includes cross-origin isolation, so that document runs
/// in the site's isolated renderer: one more renderer, never more, however many documents were ever answered
/// so. The rest keep sharing. (Not `Origin-Agent-Cluster`: on a cmux-page origin it hits a Chromium CHECK.)
///
/// A document cannot move between renderers, so the choice takes effect on the chat's next load: a new
/// chat, a restore, a reload or a hibernated chat waking up. Focus moving to a chat already loaded does not
/// reload it; that chat moves on its next load, and the chat that had the renderer leaves it on its own.
///
/// Only while a chat streams (``streaming``, from the App's turn states): with nothing streaming no chat's work
/// stands in front of the typed-in chat, and the isolated renderer is a whole renderer more in memory, about
/// a tenth of an empty launch (goal memory-per-chat, chat_memory_vs_empty_ratio <= 1.2). A load while nothing
/// streams shares; `CMUX_NEXT_OWN_CHAT_RENDERER=always` keeps the renderer whatever streams (A/B).
///
/// A large chat (``setDedicated(_:browser:_:)``, a session past `AgentLargeChats`' threshold) gets the isolated
/// renderer always, streaming or not (`cmux_shim_page_dedicated_renderer`): a chat of millions of events kept every
/// small chat in its renderer waiting behind its layout and stream work. Small chats keep sharing their one renderer,
/// so the memory of grouping stays. While any large chat is dedicated the focused chat is named only when it is one
/// of them: a small chat named then would join the large chats' renderer, the wait this avoids.
@MainActor
final class CEFOwnChatRenderer {
    /// The page host of agent chats (`PageEnginePolicy.agentPageID`, the shim's `kOwnRendererPageId`).
    static let chatHost = "cmux.agent"

    private var owner: ObjectIdentifier?
    /// The owner's browser once it exists; 0 before.
    private var ownerBrowser: Int32 = 0
    /// Whether a chat streams now; the owner is named only then (or always, with the override).
    private(set) var streaming = false
    private let always: Bool
    /// The browser last named to the shim; 0 for none.
    private(set) var named: Int32 = 0
    private let name: @MainActor (Int32) -> Void
    /// Large chats by page, with their browser once it exists (0 before).
    private(set) var dedicated: [ObjectIdentifier: Int32] = [:]
    /// Tells the shim whether a browser is a large chat's.
    private let mark: @MainActor (Int32, Bool) -> Void

    init(always: Bool = CEFOwnChatRenderer.alwaysFromEnvironment(), name: @escaping @MainActor (Int32) -> Void,
         mark: @escaping @MainActor (Int32, Bool) -> Void = { _, _ in }) {
        self.always = always
        self.name = name
        self.mark = mark
    }

    /// The runtime's: names and marks through the shim it has then (an older shim: no-ops).
    convenience init(shim: @escaping @MainActor () -> CEFShimLibrary?) {
        self.init(name: { shim()?.pageOwnRenderer?($0) }, mark: { shim()?.pageDedicatedRenderer?($0, $1 ? 1 : 0) })
    }

    /// Whether `page` holds a large chat, whose next load runs in the isolated renderer. `browser` is its browser
    /// when it exists; one made later is marked in ``attached(_:browser:)``.
    func setDedicated(_ page: ObjectIdentifier, browser: Int32?, _ on: Bool) {
        if on {
            let known = dedicated[page] ?? 0
            let browser = browser ?? known
            if dedicated[page] != nil, browser == known { return }
            if known > 0, known != browser { mark(known, false) }
            dedicated[page] = browser
            if browser > 0 { mark(browser, true) }
        } else {
            guard let known = dedicated.removeValue(forKey: page) else { return }
            if known > 0 { mark(known, false) }
        }
        update()
    }

    /// A page closed: it is no large chat any more, nor the owner.
    func closed(_ page: ObjectIdentifier) {
        setDedicated(page, browser: nil, false)
        guard page == owner else { return }
        owner = nil
        ownerBrowser = 0
        update()
    }

    nonisolated static func alwaysFromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        env["CMUX_NEXT_OWN_CHAT_RENDERER"] == "always"
    }

    private var streamingLoop: ObservationLoop?

    /// Follows `streaming` (``CEFEngine/followChatStreaming(_:)``); a second call replaces the first.
    func follow(_ streaming: @escaping @MainActor () -> Bool) {
        streamingLoop?.cancel()
        streamingLoop = ObservationLoop { [weak self] in self?.setStreaming(streaming()) }
    }

    /// A chat started or stopped streaming (any chat of this Mac). Takes effect on the owner's next load.
    func setStreaming(_ streaming: Bool) {
        guard streaming != self.streaming else { return }
        self.streaming = streaming
        update()
    }

    static func isAgentChat(_ url: URL?) -> Bool {
        url?.scheme == "cmux-page" && url?.host == chatHost
    }

    /// A page was given focus. An agent chat becomes the owner; any other page leaves the owner as it is.
    /// A chat focused before its browser exists is named once it does (``attached(_:browser:)``).
    func focused(_ page: ObjectIdentifier, url: URL?, browser: Int32?) {
        guard Self.isAgentChat(url) else { return }
        owner = page
        ownerBrowser = browser ?? 0
        update()
    }

    /// A page's browser exists (`CEFTab.attach`), in the turn that created it: the shim decides the chat's
    /// document after that turn, so the owner's first load already gets its renderer.
    func attached(_ page: ObjectIdentifier, browser: Int32) {
        if let known = dedicated[page], known != browser {
            if known > 0 { mark(known, false) }
            dedicated[page] = browser
            mark(browser, true)
        }
        guard page == owner else { return }
        ownerBrowser = browser
        update()
    }

    private func update() {
        let ownerIsLarge = owner.map { dedicated[$0] != nil } ?? false
        let browser = (always || streaming) && (dedicated.isEmpty || ownerIsLarge) ? ownerBrowser : 0
        guard browser != named else { return }
        named = browser
        name(browser)
    }
}
