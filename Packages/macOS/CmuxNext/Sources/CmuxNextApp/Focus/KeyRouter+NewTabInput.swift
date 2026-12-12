import CmuxNextDesign
import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextCompat
import CmuxNextTerminal

/// Owns the short interval between Cmd-T (or Cmd-N's new workspace) and the New Tab field's
/// readiness acknowledgement: every key typed from the shortcut on waits here, in order, and goes to
/// the field once it reported ready (cx-kql5h: after Cmd-N the first 2-3 keys went to the old
/// workspace, because nothing held them while the workspace and its page were made).
///
/// The hold is bounded (nightly 2026-10-11, "cannot type at all"): while a window's buffer lives,
/// every printable key of that window waits here and a second Cmd-T opens nothing, so a buffer
/// whose acknowledgement never comes would take the whole window's typing. A buffer therefore
/// ends when
/// - its pane no longer shows a New Tab page (the page was left or became a chat) or left the window,
/// - another opening begins (its keys then wait for that opening's page),
/// - the person put the keyboard somewhere himself (Cmd-L, a click in a field: `NewTabHoldKeyboard.leftByPerson`), or
/// - `holdLimit` passed since Cmd-T (one deadline per opening, also checked on each key, each opening and each focus settle).
///
/// A hold that ends with no field ready gives its keys on, in order, to what has the keyboard then,
/// but never to what had it at the opening (``NewTabHoldKeyboard``): those keys are dropped, and
/// the hold's log has their count.
@MainActor
final class NewTabInputCoordinator {
    weak var router: KeyRouter?
    private var buffers: [ObjectIdentifier: Entry] = [:] // by the window, not its number: a window with no window-server device has number 0, so all such had one hold
    /// The longest a key may wait for the New Tab field. Its readiness normally comes within one
    /// page render; past this the hold ends with no field ready (see the class comment), and later keys go where the keyboard is.
    var holdLimit: Duration = KeyRouter.typeAheadWait
    /// The same for a page that does not exist yet (Cmd-N): the daemon makes the workspace and its
    /// first tab first, so the field comes later than in a pane that already shows.
    var incomingHoldLimit: Duration = KeyRouter.typeAheadWait + .seconds(2)
    /// Injected for tests; the hold limit is the only time this coordinator reads.
    var now: () -> ContinuousClock.Instant = { ContinuousClock.now }
    /// Runs `fire` once `limit` from now (injected for tests), detached: never inside the opening run's `ActionRunScope`.
    var scheduleDeadline: (_ limit: Duration, _ fire: @escaping @MainActor @Sendable () -> Void) -> Task<Void, Never> = { limit, fire in
        Task.detached(priority: .high) {
            // wakeup-allow: one-shot bound on a New Tab key hold; cancelled when the hold ends first
            do { try await Task.sleep(for: limit) } catch { return }
            await fire()
        }
    }

    private final class Entry {
        let buffer: NewTabInputBuffer
        /// What had the keyboard at the opening: it gets no key of a hold that ends with no field ready.
        let keyboard: NewTabHoldKeyboard
        let limit: Duration
        /// The tab the pane showed at Cmd-T, by each id that the hold knows (`tabMade`): the opening only until the page shows.
        var opened: Set<String>
        weak var pane: PaneController?
        weak var window: NSWindow?
        /// The open put the page's tab on screen (`didShow`).
        var shown = false
        var deadline: Task<Void, Never>?
        /// A page that does not exist yet (Cmd-N's new workspace, `beginIncoming`): its tab key
        /// comes with its readiness; until then the hold owns its window's keys.
        let incoming: IncomingPage?

        init(buffer: NewTabInputBuffer, keyboard: NewTabHoldKeyboard, limit: Duration, opened: String?, pane: PaneController?, window: NSWindow,
             incoming: IncomingPage? = nil) {
            self.buffer = buffer
            self.keyboard = keyboard
            self.limit = limit
            self.opened = Set([opened, opened.flatMap { pane?.services.agentTabs.resolve($0) }].compactMap { $0 })
            self.pane = pane
            self.window = window
            self.incoming = incoming
        }

        /// Whether the opening still owns the window's keys: its pane, in its window, shows its New
        /// Tab page (or, until the page shows, the tab it showed before). An incoming page's hold
        /// owns them until its readiness, its creation's end or its limit.
        /// After the page showed, the tab that the pane showed before is not the opening's, also when it is a New Tab page: the person went back to it.
        var owns: Bool {
            guard let window else { return false }
            if incoming != nil { return true }
            guard let pane, pane.view.window === window, !pane.view.isHiddenOrHasHiddenAncestor else { return false }
            guard let key = pane.currentTabKey else { return !shown || pane.stripModel.selectedID.map { pane.services.agentTabs.isNewTabPage($0.rawValue) } == true } // or its page waits for its frame (`PaneController.apply`)
            if opened.contains(key) { return !shown || pane.stripModel.selectedID.map { !opened.contains($0.rawValue) && (pane.services.agentTabs.isNewTabPage($0.rawValue) || LocalPageTab.page(of: $0.rawValue) == .nativeNewTab) } == true } // the tab of the key, by each id that it had in this hold (or its new tab waits for its frame)
            return pane.services.agentTabs.isNewTabPage(key) || LocalPageTab.page(of: key) == .nativeNewTab
        }
    }

    /// The page an incoming hold waits for: its token rides on the new workspace's first New Tab page
    /// (`WorkspaceSpawn.inputToken`, `attachIncoming`), and its tab key arrives with its readiness.
    final class IncomingPage {
        var key: String?
        var claimed = false
        /// New Window: the hold takes every window's keys and follows the page to its new window.
        var followsNewWindow = false
        weak var pageWindow: NSWindow?
        /// The page's view at readiness (a split's provisional key stops resolving later).
        weak var view: AgentPaneView?
        /// The Chromium page whose field took the hold's readiness (``AgentPaneView/typeHeldText(of:appIsActive:)``).
        weak var readyPage: AgentPaneView?
    }

    init(router: KeyRouter) { self.router = router }

    /// A New Window hold is waiting: it takes every window's keys until its page shows.
    var followsNewWindow: Bool { buffers.values.contains { $0.incoming?.followsNewWindow == true } }

    /// The last hold events (begin, capture, drain, release and why), for `debug.focus`.
    private(set) var log: [String] = []
    private func note(_ event: String, _ entry: Entry?) {
        let age = entry.map { " +\(Int((now() - $0.buffer.began) / .milliseconds(1)))ms" } ?? ""
        log.append("\(event)\(age)")
        if log.count > 60 { log.removeFirst(log.count - 60) }
    }

    func begin(for pane: PaneController) -> String? {
        guard let router, let window = pane.view.window else { return nil }
        // One opening at a time per window: an earlier one ends here, and its keys wait for this page.
        let replaced = entry(for: window), earlier = replaced?.keyboard.persons == true ? replaced?.buffer.takeKeys() ?? [] : [] // a script's hold: its keys were typed where the keyboard is, and go on there now
        release(in: window)
        let keyboard = NewTabHoldKeyboard(in: window, persons: ActionRunScope.isPersonsAction(), replacing: replaced?.keyboard, standIn: TerminalHostView.keyboardOwner, drawn: { $0.isChromiumPageWindow ? AgentPaneView.chromiumAgentPane(under: $0, in: window) : nil }, dispatch: router.inputDispatch)
        // The pane focus had at the opening, when the opening may move focus (a person's, not a script's).
        var focusedAtOpening = ActionRunScope.viewChangeAllowed() ? pane.services.windowController(showing: pane)?.focus.state.pane : nil
        let ready = IncomingPage(), openedAtBegin = Set([pane.currentTabKey, pane.currentTabKey.flatMap { pane.services.agentTabs.resolve($0) }].compactMap { $0 })
        let buffer = NewTabInputBuffer(began: now(), held: earlier, focusField: { [weak pane, weak window] in
            if let pane, let window, let key = pane.currentTabKey, LocalPageTab.page(of: key) == .nativeNewTab, !openedAtBegin.contains(key) {
                guard let host = NativeNewTabHostingView.shown(in: pane.view), host.hasLaidOut, let field = host.fieldView, field.window === window else { return false }
                return field.holdsKeyboard || FocusRoute(.person, "the new tab the person opened: its field").moveKeyboard(in: window, to: field)
            }
            guard let pane, let window, let key = pane.currentTabKey, pane.services.agentTabs.isNewTabPage(key),
                  let view = pane.services.agentTabs.existingView(key), view.window === window,
                  !view.isHiddenOrHasHiddenAncestor else { return false }
            // A Chromium page window may be key: the shell takes it back, so later keys follow.
            // Never from another cmux window the person moved to since Cmd-T: their keys go there.
            // A Chromium page's own grant moves the keys to its page window: the shell does not take
            // them first (one key-window change, #24913).
            if !window.isKeyWindow, NSApp.isActive {
                guard window.mayTakeKey(from: NSApp.keyWindow) else { return false }
                if view.chromiumPage == nil { FocusRoute(.person, "the new tab the person opened: its window").makeKey(window) }
            }
            // The window refuses a page's web view outside an input event and the focus model's own
            // moves while the model names another pane (AgentPaneView.refusesSelfFocus), and the
            // readiness is neither. A page opened cold in a pane focus had not reached (another
            // pane's +: no spare, so no `focusPane`) never drained: its keys waited for the limit and
            // went to the old pane. The model moves first, as the responder change would tell it: once,
            // and only while focus is still where the opening left it (a click elsewhere since then wins).
            if let focus = pane.services.windowController(showing: pane)?.focus, let from = focusedAtOpening, from != pane.paneKey, focus.state.pane == from {
                focusedAtOpening = nil
                focus.send(.focusPane(pane.paneKey, source: .programmatic))
            }
            // A Chromium page takes the keys in its own window (a child of this one).
            if view.chromiumPage != nil {
                view.focusChat()
                ready.readyPage = view
                return true
            }
            guard !view.waitsForChromium, let webView = view.webKitViewIfLoaded else { return false }
            return FocusRoute(.person, "the new tab the person opened: its page").moveKeyboard(in: window, to: webView)
        }, deliver: { [weak router, weak window] event in
            guard let router, let window else { return }
            Self.replay(NewTabInputBuffer.retarget(event, to: window), held: event, in: window, router: router, keyboard: keyboard, readyPage: ready.readyPage)
        })
        let entry = Entry(buffer: buffer, keyboard: keyboard, limit: holdLimit, opened: pane.currentTabKey, pane: pane, window: window)
        install(entry, in: window)
        note("begin page opened=\(pane.currentTabKey ?? "-")", entry)
        return buffer.token
    }

    /// Cmd-N (a person's new workspace on the New Tab page, shown in `window`): from this moment
    /// every key of `window` waits for the new page's field. The new workspace's first New Tab page
    /// carries the token (`WorkspaceSpawn.inputToken`); its readiness names its tab and sends the keys there. The
    /// creation ends the hold when it fails or makes no page (`endIncoming`).
    func beginIncoming(in window: NSWindow?, followsNewWindow: Bool = false) -> String? {
        guard let router, let window else { return nil }
        let replaced = entry(for: window), earlier = replaced?.keyboard.persons == true ? replaced?.buffer.takeKeys() ?? [] : [] // a script's hold: its keys were typed where the keyboard is, and go on there now
        release(in: window)
        let keyboard = NewTabHoldKeyboard(in: window, persons: ActionRunScope.isPersonsAction(), replacing: replaced?.keyboard, standIn: TerminalHostView.keyboardOwner, dispatch: router.inputDispatch)
        let target = IncomingPage()
        target.followsNewWindow = followsNewWindow
        let services = router.services
        let buffer = NewTabInputBuffer(began: now(), held: earlier, focusField: { [weak services, weak window] in
            // The page shows in this window (FirstTabHold), or a New Window's, before it takes keys.
            guard let services, let window, let key = target.key,
                  let view = target.view ?? (services.agentTabs.isNewTabPage(key) ? services.agentTabs.existingView(key) : nil),
                  view.model.newTab != nil, let shown = view.window,
                  shown === window || target.followsNewWindow, !view.isHiddenOrHasHiddenAncestor else { return false }
            // A Chromium page window or the old window may be key: the page's window takes it. A
            // Chromium page's grant (below) moves the keys itself: one key-window change (#24913).
            if !shown.isKeyWindow, NSApp.isActive, view.chromiumPage == nil { FocusRoute(.system, "an incoming new tab: its window").makeKey(shown) }
            target.pageWindow = shown
            if view.chromiumPage != nil {
                view.focusChat()
                target.readyPage = view
                return true
            }
            guard !view.waitsForChromium, let webView = view.webKitViewIfLoaded else { return false }
            return FocusRoute(.system, "an incoming new tab: its page").moveKeyboard(in: shown, to: webView)
        }, deliver: { [weak router, weak window] event in
            // Ready: the page's window. Not ready (the limit, a failed creation): the key window.
            guard let router, let to = target.pageWindow ?? (target.followsNewWindow ? NSApp.keyWindow : nil) ?? window else { return }
            Self.replay(NewTabInputBuffer.retarget(event, to: to), held: event, in: to, router: router, keyboard: keyboard, readyPage: target.readyPage)
        })
        let entry = Entry(buffer: buffer, keyboard: keyboard, limit: incomingHoldLimit, opened: nil, pane: nil, window: window, incoming: target)
        install(entry, in: window)
        note("begin incoming", entry)
        return buffer.token
    }

    /// A New Tab page took the incoming hold's `token` (the page of the workspace its Cmd-N made):
    /// the creation's end keeps the hold until that page's readiness.
    func attachIncoming(_ token: String) { buffers.values.first(where: { $0.buffer.token == token })?.incoming?.claimed = true }

    /// Every window's hold tries to drain (a page joined its window: FirstTabHold).
    func flushAll() { for entry in Array(buffers.values) { flush(in: entry.window) } }

    /// The person ran a command that puts the keyboard somewhere himself (Focus Location). When a text input has `window`'s keyboard now, the window's hold moves it nowhere from now on, and ends at its next `flush` or key.
    func personMovedKeyboard(in window: NSWindow?) { if let window { entry(for: window)?.keyboard.personMoved(to: window.firstResponder) } }

    /// The creation behind `token` ended. With no page made for it (it failed, or made a terminal),
    /// the hold ends with no field ready (see the class comment); a page made keeps the hold until its readiness.
    func endIncoming(_ token: String?, pageMade: Bool) {
        guard let token, let (key, entry) = buffers.first(where: { $0.value.buffer.token == token }) else { return }
        guard !pageMade || entry.incoming?.claimed != true else { return }
        if entry.window != nil { release(entry, why: "creation made no page") } else { buffers[key] = nil }
    }

    /// A New Tab page `key` reported its field ready with `token`: the hold that gave it the token
    /// (in whatever window) sends its keys there.
    func pageReady(_ token: String, key: String) {
        guard let entry = buffers.values.first(where: { $0.buffer.token == token }), let window = entry.window else { return }
        entry.incoming?.key = key
        entry.incoming?.view = router?.services?.agentTabs.existingView(key)
        note("ready incoming \(key)", entry)
        entry.buffer.acknowledge(token)
        flush(in: window)
    }

    /// `window`'s hold, else a New Window hold, which takes every window's keys until its page shows.
    private func entry(for window: NSWindow) -> Entry? {
        held(in: window) ?? buffers.values.first { $0.incoming?.followsNewWindow == true }
    }

    private func held(in window: NSWindow) -> Entry? { buffers[ObjectIdentifier(window)].flatMap { $0.window === window ? $0 : nil } } // a gone window's entry is no new window's at its address
    private func remove(_ entry: Entry) { buffers = buffers.filter { $0.value !== entry } }

    /// Sends a held key on to `window` as `CmuxApplication.sendEvent` would. The pane gesture monitor
    /// never saw it (the router took it before AppKit's dispatch; `NSWindow.sendEvent` runs no
    /// monitor), so the agent pane that gets it judges the person's original key (`held`) here: a
    /// Return typed before the New Tab field was ready still runs its terminal line (cx-hnpxh).
    /// A key the router does not take (a newer creation's hold takes its keys there) is dropped when
    /// `keyboard` says so: it would go to what had the keyboard when the hold opened. A key that types
    /// text goes into `readyPage`, the Chromium page whose field took the hold's readiness, through its
    /// input bridge while cmux is not active (``AgentPaneView/typeHeldText(of:appIsActive:)``): no
    /// window is key then, so Chromium drops the key event, and the router's type-ahead would keep it.
    static func replay(_ event: NSEvent, held: NSEvent, in window: NSWindow, router: KeyRouter, keyboard: NewTabHoldKeyboard? = nil, readyPage: AgentPaneView? = nil) {
        if readyPage?.typeHeldText(of: event) == true { return }
        router.dispatchingSynthetic(event) {
            guard !router.interceptKeyDown(event, in: window, heldBefore: true) else { return }
            // A page in Chromium has the keys in its own window, a child of this one: the key window,
            // or (the app not active yet) the shown agent page's window.
            if let page = AgentPaneView.chromiumPageWindow(in: window) {
                if keyboard?.drops(keyFor: page) == true { return }
                AgentPaneView.chromiumAgentPane(under: page, in: window)?.judge(held, eventWindow: page)
                return page.sendEvent(event)
            }
            if keyboard?.drops(keyFor: window.firstResponder) == true { return }
            var view = window.firstResponder as? NSView
            while let current = view, !(current is AgentPaneView) { view = current.superview }
            (view as? AgentPaneView)?.judge(held, eventWindow: window)
            window.sendEvent(event)
        }
    }

    private func install(_ entry: Entry, in window: NSWindow) {
        let key = ObjectIdentifier(window)
        let buffer = entry.buffer
        entry.deadline = scheduleDeadline(entry.limit) { [weak self, weak buffer] in
            guard let self, let buffer else { return }
            deadlinePassed(key: key, buffer: buffer)
        }
        buffers[key] = entry
    }

    /// The open put the page's tab on screen: leaving it now ends the hold at once.
    func didShow(in window: NSWindow?) { if let window { held(in: window)?.shown = true } }

    /// The daemon made the tab that the app made under the id `first`: a hold whose key came on that tab knows it by
    /// the store's id too from now on. The store answers for `first` only until its tree no longer lists that id
    /// (`AgentTabStore.releaseGoneTabs`), so a later key can not ask the store.
    func tabMade(_ first: String, in tabs: AgentTabStore) {
        for entry in buffers.values where entry.opened.contains(first) { entry.opened.insert(tabs.resolve(first)) }
    }

    /// The open showed its tab with a page view that was there before the key. When that view had the keyboard at the key, the hold has no owner, so an end with no field ready gives its keys to that view (`NewTabHoldKeyboard.newTabTook`).
    /// Not when the tab that the pane showed at the key has that view still: the selection did not move then. The hold knows the view of a page window from the key (`begin`): after this show 2 page views are at one place.
    func tookPage(in pane: PaneController) {
        guard let window = pane.view.window, let entry = held(in: window) else { return }
        let tabs = pane.services.agentTabs
        guard let view = pane.stripModel.selectedID.flatMap({ tabs.existingView($0.rawValue) }) else { return }
        guard !entry.opened.contains(where: { tabs.existingView($0) === view }) else { return }
        entry.keyboard.newTabTook(view)
    }

    /// The New Tab page `tab` this hold opened closed before the daemon made it: its held keys go with it.
    func drop(tab: String, in window: NSWindow?) { if let window, let entry = entry(for: window), entry.pane?.currentTabKey == tab || entry.pane?.stripModel.selectedID?.rawValue == tab { entry.buffer.discard(); release(entry, why: "closed before created") } }

    /// The opening failed: the hold ends with no field ready (see the class comment).
    func cancel(in window: NSWindow?) { if let window { release(in: window, why: "open failed") } }

    func capture(_ event: NSEvent, in keyWindow: NSWindow?) -> Bool {
        // A Chromium page window is a child of the shell, which keys the hold.
        let window = keyWindow.map { router?.focus(for: $0).0?.window ?? $0 }
        // A chord (Cmd-V, Cmd-T, a menu key) never runs before keys typed ahead of it: the hold ends
        // and they go on first (Cmd-W of a page that never took the keyboard: they are dropped, as at every end).
        if let window, let entry = entry(for: window), !entry.buffer.replaying,
           KeyRouter.isChord(event.modifierFlags), entry.buffer.hasPending {
            if preservesNewTabHold(for: event, in: window, keyWindow: keyWindow) { return false }
            release(entry, why: "chord")
            return false
        }
        // Text and Delete wait; any other plain key (Return, Tab, an arrow, Escape) waits only behind
        // held keys, so it never runs before the text typed ahead of it.
        guard let router, let window, let entry = entry(for: window),
              !KeyRouter.isChord(event.modifierFlags),
              KeyRouter.isPrintable(event) || event.keyCode == KeyRouter.deleteKeyCode || entry.buffer.hasPending
        else { return false }
        guard !entry.buffer.replaying else { return false }
        let (controller, kind) = router.focus(for: keyWindow)
        guard kind == .content, controller != nil else {
            // Focus left the content (a sidebar or bar field): held text goes on first, in order.
            note("pass key (focus \(kind))", entry)
            if entry.buffer.hasPending { release(entry, why: "focus left content") }
            return false
        }
        // The hold ended: the held keys go on first, then this one, in typing order.
        if entry.keyboard.leftByPerson || expired(entry) || !entry.owns {
            release(entry, why: entry.keyboard.leftByPerson ? "the person moved the keyboard, at key" : expired(entry) ? "limit at key" : "not owned at key (tab \(entry.pane?.currentTabKey ?? "-"))")
            return false
        }
        note("hold key #\(entry.buffer.count + 1)", entry)  // never characters: desync reports keep this log
        return entry.buffer.capture(event)
    }

    func acknowledge(_ token: String, in window: NSWindow?) {
        guard let window else { return }
        let entry = held(in: window)
        note("ready \(entry?.buffer.token == token ? "match" : "other")", entry)
        entry?.buffer.acknowledge(token)
        flush(in: window)
    }

    func flush(in window: NSWindow?) {
        guard let window, let entry = entry(for: window), !entry.buffer.draining, !entry.buffer.replaying else { return }
        // A hold that the person left never drains: a drain gives its field the keyboard, with a held key or with none (Cmd-T then Cmd-L: the page's readiness took the keyboard from the address field, whose card closed). It ends here.
        if !entry.keyboard.leftByPerson, entry.buffer.drain() {
            note("drained to field", entry)
            entry.deadline?.cancel()
            remove(entry)
        } else if entry.keyboard.leftByPerson || expired(entry) || !entry.owns {
            release(entry, why: entry.keyboard.leftByPerson ? "the person moved the keyboard" : expired(entry) ? "limit" : "not owned (tab \(entry.pane?.currentTabKey ?? "-"))")
        }
    }

    /// Ends the window's hold and gives its keys on, in typing order (`release(_:why:)`).
    private func release(in window: NSWindow, why: String = "replaced") { if let entry = entry(for: window) { release(entry, why: why) } }

    private func release(_ entry: Entry, why: String) {
        remove(entry)
        let focus = NSApp.keyWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        note("release: \(why), \(entry.buffer.hasPending ? "keys" : "no keys") to \(focus)", entry)
        entry.deadline?.cancel()
        entry.keyboard.endedUnready = true // no field is ready; a drain (`flush`) never comes here: its field gets every key
        entry.buffer.release()
        if entry.keyboard.dropped > 0 { note("dropped \(entry.keyboard.dropped) keys (\(why)): what had the keyboard at the opening still has it", entry) }
    }

    /// The hold limit of `buffer` passed. Only that hold ends (a later opening in the window keeps
    /// its own), and it ends even when its window closed, so no entry outlives it.
    private func deadlinePassed(key: ObjectIdentifier, buffer: NewTabInputBuffer) {
        guard let entry = buffers[key], entry.buffer === buffer else { return }
        guard let window = entry.window else { buffers[key] = nil; return } // the window is gone: its keys go with it
        flush(in: window)
    }

    private func expired(_ entry: Entry) -> Bool { now() - entry.buffer.began >= entry.limit }

    /// Whether `window` holds keys for an opening (debug and tests).
    func isHolding(in window: NSWindow?) -> Bool { window.map { held(in: $0) != nil } ?? false }

    /// A creation that moves `window`'s focus opened its hold (``CreationInputCoordinator/begin``), the person's newer intent: this
    /// hold ends, and its keys run again in typing order through the key router, into that hold. Before, keys typed after Cmd-N
    /// then Ctrl-` waited for the New Tab page and went to its field (#30271 smoke, step 16).
    func creationTookKeys(in window: NSWindow) { release(in: router?.focus(for: window).0?.window ?? window, why: "a creation took the keys") }
}
