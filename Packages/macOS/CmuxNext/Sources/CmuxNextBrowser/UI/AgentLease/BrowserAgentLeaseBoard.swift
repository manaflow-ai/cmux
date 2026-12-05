public import AppKit
import CmuxNextDesign
public import Observation

/// What each browser tab's automation lease shows, and the person's two actions on it
/// (plans/cmux-next/automation-lease.md, "Rendering"). The browser host owns the lease state
/// machine; the App feeds its `lease` frames here (`set(_:for:)`) and the page and the tab strip
/// render them: the agent's border and badge while it drives, the Take over card under the pointer,
/// and the Hand back pill while the person holds the tab.
///
/// Input never takes a tab from its agent (Lawrence 2026-12-03, after an agent's eval failed with
/// "the person used this tab"): ``blocksInput(_:keyWindow:)`` keeps a person's clicks, scrolls and
/// keys off a page an agent drives, before AppKit delivers them, for both engines. Only Take over
/// moves the tab to the person.
@MainActor
@Observable
public final class BrowserAgentLeaseBoard {
    /// One tab's lease, as the page and its tab show it.
    public struct Lease: Equatable, Sendable {
        /// The agent's name (its cursor tag's text).
        public var agent: String
        /// The holder's session: its presence color's key.
        public var session: String
        /// The agent drives (input stays off the page); false: the person holds the tab.
        public var agentDrives: Bool
        /// While the person holds the tab: one of the agent's calls waits for it.
        public var agentWaits: Bool

        public init(agent: String, session: String, agentDrives: Bool, agentWaits: Bool = false) {
            self.agent = agent
            self.session = session
            self.agentDrives = agentDrives
            self.agentWaits = agentWaits
        }

        /// Who holds the tab, in words (the tab chip's mark, for VoiceOver).
        public var summary: String {
            agentDrives ? Strings.agentLeaseUsing(agent) : agentWaits ? Strings.agentLeaseWaiting(agent) : Strings.agentLeaseTookOver(agent)
        }

        /// From the host's wire state (`driving`, `paused`, `user_driving`); an unknown or missing
        /// state draws as driving, never as the person's.
        public static func agentDrives(wireState: String?) -> Bool {
            wireState != "paused" && wireState != "user_driving"
        }
    }

    /// The person's lease actions (the `lease.user` ops).
    public enum Action: Sendable {
        case takeOver
        case handBack
    }

    /// Leases by tab id (`BrowserTabID.rawValue`, the host's target id).
    public private(set) var leases: [String: Lease] = [:]
    /// The tab whose driven page is under the pointer (its Take over card shows), nil for none.
    public private(set) var hoveredTab: String?
    /// Bumps when the person's input to a driven page was kept off it: its card answers.
    public private(set) var refusedInputs: [String: Int] = [:]
    /// Runs the person's action on a tab (the App sends `lease.user`).
    @ObservationIgnored public var perform: ((Action, String) -> Void)?
    /// The agent's color for a session (its presence color, as its cursor's).
    @ObservationIgnored public var color: (String) -> NSColor = { _ in .controlAccentColor }

    /// Chromes that show a page (``track(_:)``), for the input guard's hit tests.
    @ObservationIgnored private var chromes: [ObjectIdentifier: WeakChrome] = [:]
    /// Mouse buttons whose press the guard kept off a page: their drags and release stay off too.
    @ObservationIgnored private var keptButtons: Set<Int> = []
    /// Keys whose key down the guard kept off a page: their key up stays off too.
    @ObservationIgnored private var keptKeys: Set<UInt16> = []
    /// Tabs an agent drives now: the guard's O(1) exit when there is none.
    @ObservationIgnored private var drivenCount = 0

    public init() {}

    public func lease(for tab: String) -> Lease? { leases[tab] }

    /// A lease frame: `lease` nil when the tab's lease ended.
    public func set(_ lease: Lease?, for tab: String) {
        guard leases[tab] != lease else { return }
        leases[tab] = lease
        drivenCount = leases.values.count { $0.agentDrives }
        if lease?.agentDrives != true, hoveredTab == tab { hoveredTab = nil }
        if lease == nil { refusedInputs[tab] = nil }
    }

    /// The person's Take over or Hand back on `tab`.
    public func run(_ action: Action, on tab: String) { perform?(action, tab) }

    /// `chrome` shows pages: the guard checks it while an agent drives its tab.
    func track(_ chrome: BrowserChromeView) {
        let presenter = chromes[ObjectIdentifier(chrome)]?.presenter ?? BrowserAgentLeasePresenter(chrome: chrome, board: self)
        chromes[ObjectIdentifier(chrome)] = WeakChrome(chrome: chrome, presenter: presenter)
        chromes = chromes.filter { $0.value.chrome != nil }
    }

    /// `chrome` shows a tab (each bind): it shows that tab's lease, and the guard checks it.
    public func follow(_ chrome: BrowserChromeView) {
        track(chrome)
        chromes[ObjectIdentifier(chrome)]?.presenter.follow()
    }

    // MARK: Input guard

    /// Whether `event` must not reach its page: true for a person's click, drag, scroll, gesture or
    /// pointer move over a page an agent drives, and a key typed into one (`keyWindow`'s focus). App
    /// shortcuts still work: a Command key goes on unless it edits the page (paste, cut, undo, redo,
    /// select all). The App calls this from its event dispatch, after its own key router, right
    /// before AppKit delivers the event. A kept press or key keeps its release; a hover shows the
    /// Take over card, and a kept press or key makes the card answer.
    public func blocksInput(_ event: NSEvent, keyWindow: NSWindow?) -> Bool {
        blocksInput(event, in: event.window, keyWindow: keyWindow)
    }

    /// ``blocksInput(_:keyWindow:)`` for an event in `window` (the event's own window in the app).
    func blocksInput(_ event: NSEvent, in window: NSWindow?, keyWindow: NSWindow?) -> Bool {
        guard drivenCount > 0 || !keptButtons.isEmpty || !keptKeys.isEmpty || hoveredTab != nil else { return false }
        switch event.type {
        case .keyDown:
            // A key's release stays off the page only when its latest press did: a press that went
            // elsewhere (its kept press's release went to another app) keeps its own release.
            guard let tab = drivenTabWithKeyboard(keyWindow), !Self.passesKey(event) else {
                keptKeys.remove(event.keyCode)
                return false
            }
            keptKeys.insert(event.keyCode)
            hover(tab)
            refused(tab)
            return true
        case .keyUp:
            return keptKeys.remove(event.keyCode) != nil
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            guard let tab = drivenTab(under: event, in: window) else {
                keptButtons.remove(event.buttonNumber)
                return false
            }
            keptButtons.insert(event.buttonNumber)
            hover(tab)
            refused(tab)
            return true
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            return keptButtons.contains(event.buttonNumber)
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            return keptButtons.remove(event.buttonNumber) != nil
        case .mouseMoved:
            let tab = drivenTab(under: event, in: window)
            hover(tab ?? tabOfCard(under: event, in: window))
            // The page sets no cursor of its own while it takes no input (no I-beam over its text).
            if tab != nil { NSCursor.arrow.set() }
            return tab != nil
        case .mouseEntered, .mouseExited, .cursorUpdate:
            // These belong to their tracking area's view (a tab chip, a divider, the sidebar), which may
            // be beside the page with the pointer already over it: only the page's own stay off it.
            let tab = drivenTab(under: event, in: window)
            hover(tab ?? tabOfCard(under: event, in: window))
            guard let tab, let owner = event.trackingArea?.owner as? NSView else { return false }
            return isInPage(owner, of: tab)
        case .appKitDefined:
            // The person left the app (Command-Tab, a click in another app): no pointer move tells the guard
            // the page is no longer under the pointer, so it must not stay dimmed behind the next app.
            if event.subtype == .applicationDeactivated { hover(nil) }
            return false
        case .scrollWheel, .magnify, .rotate, .swipe, .smartMagnify, .beginGesture, .endGesture, .pressure:
            return drivenTab(under: event, in: window) != nil
        default:
            return false
        }
    }

    /// Command keys that change the page's content or selection stay off a driven page; other
    /// Command keys are the app's (new tab, switch, palette) and go on. Plain keys (Escape too) stay off.
    static func passesKey(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command) else { return false }
        // Command-Delete and Command-Forward-Delete delete to the line's start or end in a field.
        if let special = event.specialKey, special == .delete || special == .deleteForward || special == .backspace { return false }
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        return !["v", "x", "z", "y", "a"].contains(key)
    }

    /// Whether `view` is in `tab`'s page: under its view, or in a Chromium page's child window.
    private func isInPage(_ view: NSView, of tab: String) -> Bool {
        guard let chrome = drivenChromes().first(where: { $0.tab.id.rawValue == tab }) else { return false }
        let page = chrome.tab.contentView
        if view === page || view.isDescendant(of: page) { return true }
        return view.window.map { Self.isPageWindow($0, of: page) } ?? false
    }

    private func hover(_ tab: String?) {
        if hoveredTab != tab { hoveredTab = tab }
    }

    private func refused(_ tab: String) {
        refusedInputs[tab, default: 0] &+= 1
    }

    /// The driven tab whose page has the keyboard in `keyWindow`: a WebKit page's view is the first
    /// responder in the chrome's window, or a Chromium page's own child window is key.
    private func drivenTabWithKeyboard(_ keyWindow: NSWindow?) -> String? {
        guard let keyWindow else { return nil }
        for chrome in drivenChromes() {
            let page = chrome.tab.contentView
            if keyWindow === chrome.window {
                if let responder = keyWindow.firstResponder as? NSView, responder === page || responder.isDescendant(of: page) {
                    return chrome.tab.id.rawValue
                }
            } else if Self.isPageWindow(keyWindow, of: page) {
                return chrome.tab.id.rawValue
            }
        }
        return nil
    }

    /// The driven tab whose page is where `event` lands: the hit view in the chrome's window is in
    /// the page (not a bar or card over it), or the event's window is a Chromium page's child window.
    /// An event in the overlay host (the page's cards) or another window (a sheet, a popover) is not
    /// the page's.
    private func drivenTab(under event: NSEvent, in window: NSWindow?) -> String? {
        guard let window, !(window is OverlayHostPanel) else { return nil }
        for chrome in drivenChromes() {
            let page = chrome.tab.contentView
            if window === chrome.window {
                guard let root = window.contentView?.superview ?? window.contentView else { continue }
                let hit = root.hitTest(root.convert(event.locationInWindow, from: nil))
                if let hit, hit === page || hit.isDescendant(of: page) { return chrome.tab.id.rawValue }
            } else if Self.isPageWindow(window, of: page),
                      window.contentView.map({ $0.bounds.contains($0.convert(event.locationInWindow, from: nil)) }) ?? true {
                // In a Chromium page's child window, inside it: a pointer leaving it is not on the page.
                return chrome.tab.id.rawValue
            }
        }
        return nil
    }

    /// The driven tab whose Take over card the pointer is on (the card is in the overlay host, over
    /// the page): moving onto it keeps the card open.
    private func tabOfCard(under event: NSEvent, in window: NSWindow?) -> String? {
        guard let window, window is OverlayHostPanel else { return nil }
        for chrome in drivenChromes() {
            guard let card = BrowserAgentLeasePresenter.card(on: chrome), card.window === window else { continue }
            if card.bounds.contains(card.convert(event.locationInWindow, from: nil)) { return chrome.tab.id.rawValue }
        }
        return nil
    }

    /// A Chromium page's child window: on the page's own window, placed where the page is.
    static func isPageWindow(_ window: NSWindow, of page: NSView) -> Bool {
        guard let owner = page.window, window.parent === owner else { return false }
        return CEFTab.frame(window.frame, isPlacedAt: owner.convertToScreen(page.convert(page.bounds, to: nil)))
    }

    /// Tracked chromes on screen whose shown tab an agent drives.
    private func drivenChromes() -> [BrowserChromeView] {
        chromes.values.compactMap(\.chrome).filter { chrome in
            chrome.window != nil && !chrome.isHiddenOrHasHiddenAncestor && !chrome.isAwaitingTab
                && leases[chrome.tab.id.rawValue]?.agentDrives == true
        }
    }

    private struct WeakChrome {
        weak var chrome: BrowserChromeView?
        let presenter: BrowserAgentLeasePresenter
    }
}
