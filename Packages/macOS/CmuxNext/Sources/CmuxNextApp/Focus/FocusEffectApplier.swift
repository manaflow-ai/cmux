import AppKit
import CmuxNextActions
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextFocus
import CmuxNextFocusUI
import CmuxNextTerminal
import CmuxNextCompat

/// Makes one window's AppKit first responder, WebKit/CEF page focus,
/// `LayoutModel` focus and the registry context match its `FocusState`
/// (plans/cmux-next/focus.md section 4). Idempotent: every effect compares
/// first. When the target content is not presented yet it does nothing;
/// the pane's `contentPresented` event re-applies. Ghostty surface focus
/// follows the responder (first responder in the key window).
final class FocusEffectApplier: FocusEffectApplying {
    private unowned let controller: WindowController
    /// The CEF page this window gave focus to, and the key changes focusing one makes (#24913).
    private lazy var pageFocus = ChildPageFocus(keys: AppKitKeyWindows(), canTakeKeys: { ($0 as? CEFTab)?.canTakeKeys ?? true },
                                                keepAsk: { ($0 as? CEFTab)?.keepFocusAsk() }, dropAsk: { ($0 as? CEFTab)?.dropFocusAsk() }) { [weak self] page, focused in
        // Counted with in-tree pages on (`debug.focus` in_tree_guards): no page window should exist then.
        InTreePages.shared.guards.fired(.childPageFocus)
        if let page = page as? any BrowserTab { self?.setPageFocus(page, focused) }
    }
    /// The tab whose docked DevTools this window gave focus to.
    private weak var focusedDevTools: (any BrowserDevToolsHosting)?
    /// The in-tree page this window last gave focus to. A page asked for focus before it is in the tree keeps the ask
    /// and takes the keys when it attaches (`CEFTab.grantFocus`); once focus moved on, that ask must go, or the page
    /// takes the keyboard back from where the person is and the focus model follows it (STRESS in tree, offin-a896f429:
    /// focus never reached pane 13 of 14 while 84 Chromium tabs attached). `ChildPageFocus` drops a child-window page's.
    private weak var inTreePage: (any BrowserTab)?
    private var observers: [MainActorObservation] = []
    /// The panel bubble over this window that has the keyboard (group editor).
    private weak var overlayPanel: NSWindow?
    private var overlayPanelObserver: MainActorObservation?

    init(controller: WindowController) {
        self.controller = controller
        let center = NotificationCenter.default
        observers.append(MainActorObservation(NSWindow.didBecomeKeyNotification, center: center, read: { $0.object as? NSWindow }) { [weak self] window in
            guard let window else { return }
            self?.ownedWindowDidBecomeKey(window)
            self?.childWindowDidBecomeKey(window)
            // This window took the keys back from a page it focused, with no click (ChildPageFocus.keysReturned):
            // the model re-applies its target, which grants the page the keys again. Sent, not reported
            // as a responder change: that is dropped while effects apply, and the page would stay
            // blurred; a send during an apply is reduced once the batch ends.
            if let self, window === self.controller.window, self.pageFocus.keysReturned(to: window) {
                self.controller.focus.send(.responder(.windowOrNone, source: .programmatic))
            }
        })
        for (name, active) in [(NSApplication.didBecomeActiveNotification, true), (NSApplication.didResignActiveNotification, false)] {
            observers.append(MainActorObservation(name, center: center) { [weak self] in
                self?.controller.focus.send(.appActive(active))
                if active { self?.reclaimKeyAfterActivation() } else { self?.content?.panes.values.forEach { if case .browser(let e)? = $0.currentContent { (e.tab as? CEFTab)?.hideExtensionPopups() } } }
            })
        }
        controller.services.input.observeFocus(of: controller)
    }

    func teardown() {
        observers.removeAll()
        overlayPanelObserver = nil
    }

    /// The content the state describes. While a workspace switch is in
    /// flight the new content reports its topology before the window
    /// installs it; effects then wait for `contentPresented`.
    private var content: WorkspaceContentController? {
        guard let content = controller.content, content.workspace.id == controller.focus.state.topology.workspace else { return nil }
        return content
    }

    func apply(_ effects: [FocusEffect], state: FocusState) {
        for effect in effects {
            switch effect {
            case .select(let pane, let tab):
                if let controller = content?.paneController(key: pane) {
                    controller.applySelection(StripTabID(tab))
                } else {
                    controller.state.selection.select(tab, in: pane)
                }
            case .revealPane(let pane):
                content?.layoutModel.focus(LayoutPaneID(pane), notify: false)
            case .moveResponder(let resolved):
                moveResponder(resolved, state: state)
                publish(state.context) // the new target's own facts (a web view, the address bar), once per batch: see `publish`
            case .publishContext(let context):
                if !effects.contains(where: { if case .moveResponder = $0 { true } else { false } }) { publish(context) }
            case .browserFocusMode(let tab, let active):
                controller.services.cache.existingBrowser(tab)?.state.showsFocusModeIndicator = active
            }
        }
        for (key, entry) in controller.services.cache.browsers { entry.followKeyboard(focusedTab: state.underlying.browserTab, key: key, window: controller.window) } // the cookie card shows only over its focused tab
    }

    // MARK: Responder

    private func moveResponder(_ resolved: FocusState.Resolved, state: FocusState) {
        guard let window = controller.window else { return }
        // The parked New Tab spare draws the context a Cmd-T in the focused pane gives and takes its size once still (NewTabSparePool).
        controller.services.newTabSpares.paneLayoutDidChange(in: window)
        switch resolved {
        case .terminal(let pane, let tab):
            guard case .terminal(let entry)? = presented(pane: pane, tab: tab) else {
                // Its surface comes on a later frame (a tab this window never showed; `contentPresented`
                // re-applies). Another pane's terminal must not keep the keyboard meanwhile: its next
                // replay swaps in a fresh surface that takes the keyboard back, and focus followed it
                // there (Switch to tab from the New Tab page landed on the workspace's old pane).
                blurChildWindowPage() // nor a Chromium page window: this window takes the keys, a creation hold them in order
                resignPaneResponder(in: window)
                return
            }
            blurChildWindowPage()
            let view = entry.session.surfaceView
            if window.firstResponder !== view { FocusRoute(.system, "focus model: pane content").moveKeyboard(in: window, to: view) }
        case .browserPage(let pane, let tab):
            guard case .browser(let entry)? = presented(pane: pane, tab: tab) else { blurChildWindowPage(); resignPaneResponder(in: window); return }
            focusPage(entry.tab, in: window)
        case .devTools(let pane, let tab):
            guard case .browser(let entry)? = presented(pane: pane, tab: tab) else { blurChildWindowPage(); resignPaneResponder(in: window); return }
            focusDevTools(of: entry.tab, in: window)
        case .addressBar(let pane, let tab):
            guard case .browser(let entry)? = presented(pane: pane, tab: tab) else { blurChildWindowPage(); resignPaneResponder(in: window); return }
            blurChildWindowPage()
            // Not a bar leaving the window (its pane mid-move): an edit begun there ends at once (cx-p0fz).
            guard let bar = entry.chrome?.addressBar else { return }
            if bar.window === window, !bar.isHiddenOrHasHiddenAncestor, !responder(of: window, isInside: bar) {
                if controller.focus.isReturningToOmnibar { bar.restoreFocus() } else { bar.focus() }
                if bar.editsAsFirstResponder { controller.services.keyRouter.creationInputCoordinator.focusDidSettle(in: window) } // keys held since the key (Cmd-Shift-L) go into it now
            }
        case .findBar(let pane, let tab):
            guard case .browser(let entry)? = presented(pane: pane, tab: tab) else { blurChildWindowPage(); resignPaneResponder(in: window); return }
            blurChildWindowPage()
            if let chrome = entry.chrome, chrome.region(of: window.firstResponder as? NSView ?? window.contentView ?? NSView()) != .findBar {
                chrome.perform(.findInPage)
            }
        case .agentPage(let pane, let tab):
            guard case .agent(let view)? = presented(pane: pane, tab: tab) else { blurChildWindowPage(); resignPaneResponder(in: window); return }
            // An agent page in Chromium shows in a child window: it takes the keys like a Chromium page.
            if let page = TabContent.agent(view).childWindowTab { return focusPage(page, in: window) }
            blurChildWindowPage()
            if !responder(of: window, isInside: view) { FocusRoute(.system, "focus model: browser page").moveKeyboard(in: window, to: view.focusTarget) }
        case .page(let pane, let tab):
            guard case .page(let view)? = presented(pane: pane, tab: tab) else { blurChildWindowPage(); resignPaneResponder(in: window); return }
            // A page in Chromium shows in a child window: it takes the keys like a Chromium browser tab.
            if let page = TabContent.page(view).childWindowTab { return focusPage(page, in: window) }
            blurChildWindowPage()
            // A page with a primary input (the docked Home, a Home tab) lands the keyboard there by
            // the same rule as a conversation tab; its page view itself takes no keys.
            if TabContent.page(view).landKeyboardInPrimaryInput(in: window) { return }
            if !responder(of: window, isInside: view) { FocusRoute(.system, "focus model: page tab").moveKeyboard(in: window, to: view.focusTarget) }
        case .conversation(let pane, let tab):
            // Home's primary input, its message box (spec/app-screens.md 3).
            blurChildWindowPage()
            guard case .conversation(let view)? = presented(pane: pane, tab: tab) else {
                // No Home view yet: the previous content must not keep keys.
                resignPaneResponder(in: window)
                return
            }
            // Inside Home the keyboard stays only on a visible text input, or a transcript
            // text selection; the pane itself or a header button moves it to the box.
            _ = TabContent.conversation(view).landKeyboardInPrimaryInput(in: window)
        case .emptyPane:
            blurChildWindowPage()
            // Nothing to type into: the previous content must not keep keys.
            resignPaneResponder(in: window)
        case .sidebar, .sidebarField, .textField: blurChildWindowPage() // responder already moved by AppKit (input-spec.md B3)
        case .none: blurChildWindowPage(); resignPaneResponder(in: window)
        case .overlay:
            break
        }
    }

    /// Takes the keyboard from a view inside any pane of this window.
    private func resignPaneResponder(in window: NSWindow) {
        if let view = window.firstResponder as? NSView, controller.content?.panes.values.contains(where: { view.isDescendant(of: $0.view) }) == true {
            FocusRoute(.system, "focus model: resign pane").moveKeyboard(in: window, to: nil)
        }
    }

    /// The pane's content when it shows `tab` now, else nil (not presented yet; `contentPresented` re-applies). A stand-in's page that its
    /// daemon tab took (`TabContentCache.moveBrowser`) is still the pane's while its chrome shows it: its omnibar keeps the keyboard and the typed text.
    private func presented(pane: String, tab: String) -> TabContent? {
        guard let controller = content?.paneController(key: pane), controller.currentTabKey == tab,
              controller.view.window != nil else { return nil }
        return controller.currentContent ?? controller.daemon.store.creations.replacement(ofStandIn: tab, in: controller.pane).flatMap { controller.services.cache.browsers[$0.id] }.flatMap { controller.view.browserChrome.chrome?.shows($0.state) == true ? TabContent.browser($0) : nil }
    }

    private func focusPage(_ page: any BrowserTab, in window: NSWindow) {
        // The keyboard moves from the tools back to the page.
        let fromDevTools = focusedDevTools.map { $0 === page } ?? false
        if focusedDevTools != nil { blurDevTools() }
        if fromDevTools { pageFocus.replace(with: nil) }
        switch page.presentation {
        case .inView:
            blurChildWindowPage()
            if !responder(of: window, isInside: page.contentView) { setPageFocus(page, true) }
        case .inTree:
            // In-tree pages (InTreePages): the page's view is in this window, which stays key. No page window, no key
            // change: the grant makes the page view this window's first responder through its gate.
            blurDevTools()
            // A page that fell back to its own window (`CEFInTreeHosting.fellBack`) and has focus gives it up, and this
            // window takes the keys back from its window, as `blurChildWindowPage` does for every other target.
            if let held = pageFocus.page, held !== page {
                pageFocus.blurPage()
                reclaimKeyFromPageWindow()
            }
            if let previous = inTreePage, previous !== page { dropInTreeFocusAsk() }
            inTreePage = page
            if (page as? CEFTab)?.pendingFocus == true || !((page as? CEFTab)?.inTreeViewHasKeyboard ?? responder(of: window, isInside: page.contentView)) { setPageFocus(page, true) }
        case .childWindow:
            dropInTreeFocusAsk() // an in-tree page focused before keeps no ask (no-op with in-tree pages off)
            // The page the person left for a creation keeps no keys while it is on its way: this window takes them now (P0 INVERSE-KEY).
            if controller.services.keyRouter.creationInputCoordinator.keepsKeysFromLeftPage(controller.focus.state, in: window) { return blurChildWindowPage() }
            // Chromium's page is a child window. Its focus is sticky: while
            // this window is key because of a click, the click decides.
            // The page window has the keys: nothing in this window keeps a
            // responder (a field editor or the sidebar would show a caret).
            if window.firstResponder !== window { FocusRoute(.system, "focus model: page window").moveKeyboard(in: window, to: nil) }
            // Another Chromium page took the keys, or a click returned them to this window while
            // the selected page stayed recorded: ask again so typing reaches the selected page.
            // Its own child window taking the keys ends the ask; hidden pages keep it for later.
            // Only a click (CMUX-655): this window being key for another reason (activation, an
            // accessibility raise, the palette) is no ask, or every re-apply takes the keys away.
            if pageFocus.page === page {
                if anotherPageWindowIsKey(than: page, in: window) { pageFocus.refocus(page, afterClick: false) }
                else if controller.services.keyWindowSource() === window { pageFocus.refocus(page, afterClick: (page as? CEFTab)?.pendingFocus != true) }
                return
            }
            // One key change (#24913): the old page blurs without this window taking the keys
            // back first; the grant moves them straight to the new page window.
            pageFocus.focus(page)
        }
    }

    /// Whether the key window is one of this window's Chromium page windows (the key rule's own,
    /// never another cmux window's page or a popup's) other than `page`'s own.
    private func anotherPageWindowIsKey(than page: any BrowserTab, in window: NSWindow) -> Bool {
        guard let key = NSApp.keyWindow, key !== window, key.isChromiumPageWindow,
              paneShowingDevTools(window: key) == nil,
              ChildWindowKeyRule.shouldReclaim(facts(of: key, in: window)) else { return false }
        return (page as? CEFTab)?.isPageWindow(key) != true
    }

    /// The docked DevTools of `page` takes the keyboard (a separate target
    /// inside the pane). No DevTools open: the page keeps it.
    private func focusDevTools(of page: any BrowserTab, in window: NSWindow) {
        guard let devTools = page as? any BrowserDevToolsHosting, devTools.devTools.isOpen else {
            return focusPage(page, in: window)
        }
        // In tree the tools' view holds the keys as this window's first responder; with a DevTools window it does not.
        let inTree = window.firstResponder.flatMap { $0 as? NSView }.map { devTools.devToolsContains(view: $0) } ?? false
        if window.firstResponder !== window, !inTree { FocusRoute(.system, "focus model: devtools window").moveKeyboard(in: window, to: nil) }
        guard focusedDevTools !== devTools else { return }
        blurDevTools()
        // Not `blurChildWindowPage`: that would make this window key again.
        pageFocus.replace(with: nil)
        dropInTreeFocusAsk()
        devTools.setDevToolsFocused(true)
        focusedDevTools = devTools
    }

    private func blurDevTools() {
        guard let devTools = focusedDevTools else { return }
        focusedDevTools = nil
        devTools.setDevToolsFocused(false)
    }

    /// Focus left the in-tree page this window focused: its kept ask (if it was not in tree yet) goes.
    private func dropInTreeFocusAsk() {
        (inTreePage as? CEFTab)?.dropFocusAsk()
        inTreePage = nil
    }

    private func blurChildWindowPage() {
        dropInTreeFocusAsk()
        blurDevTools()
        pageFocus.blurPage()
        reclaimKeyFromPageWindow()
    }

    /// The target is in this window, but one of its Chromium page windows
    /// has the keys (a page Chromium activated without a click, e.g. a new
    /// tab's page window; input-spec.md B11): this window takes them back.
    /// Never activates the app (no key window while it is inactive). No key change when this
    /// window is key already (#24913).
    private func reclaimKeyFromPageWindow() {
        guard let window = controller.window else { return }
        pageFocus.reclaim(into: window) { !$0.isChromiumBubbleWindow && ChildWindowKeyRule.shouldReclaim(facts(of: $0, in: window)) }
    }

    /// AppKit makes the window that was key at deactivation key again while
    /// the app activates; the give-back that ran inside that didBecomeKey
    /// did not hold (nxdog13 desync report 3: `chromium-unchosen-key`, then
    /// W5 200 ms later). Once the app is active, a page window that is not
    /// the target gives the keys back.
    private func reclaimKeyAfterActivation() {
        if let window = controller.window, controller.services.keyRouter.creationInputCoordinator.keepsKeysFromLeftPage(controller.focus.state, in: window) { return reclaimKeyFromPageWindow() }
        switch controller.focus.state.resolved {
        case .browserPage, .devTools, .overlay: return
        case .page(let pane, let tab) where presented(pane: pane, tab: tab)?.childWindowTab != nil: return
        case .agentPage(let pane, let tab) where presented(pane: pane, tab: tab)?.childWindowTab != nil: return
        default: reclaimKeyFromPageWindow()
        }
    }

    /// What the key rule needs to know about `other`, a window that is not
    /// this cmux window.
    private func facts(of other: NSWindow, in window: NSWindow, clicked: Bool = false,
                       overPane: Bool = false, isDevTools: Bool = false) -> ChildWindowKeyRule.Facts {
        let parent: ChildWindowKeyRule.Parent = other.parent === window ? .thisWindow : other.parent == nil ? .none : .other
        return ChildWindowKeyRule.Facts(parent: parent, isPanel: other is NSPanel, isChromiumPage: other.isChromiumPageWindow,
                                        isDevTools: isDevTools, clicked: clicked, overPane: overPane,
                                        thisWindowIsActive: controller.services.windows.active === controller)
    }

    private func setPageFocus(_ page: any BrowserTab, _ focused: Bool) {
        page.setFocused(focused)
        InputJournal.shared.append(window: controller.state.id, .page(tab: page.id.rawValue, focused: focused,
                                                                      engine: page.presentation == .inView ? "webkit" : "chromium"))
    }

    private func responder(of window: NSWindow, isInside view: NSView) -> Bool {
        guard let responder = window.firstResponder as? NSView else { return false }
        return responder === view || responder.isDescendant(of: view)
    }

    /// A window this window owns became key (a sheet, a Chromium page
    /// window, the palette, a panel): this window is the active one and
    /// publishes its context, so menus and content shortcuts act where the
    /// keys go (input-spec.md bug B2). A panel bubble other than the palette
    /// (the tab group editor) is an overlay while it has the keys (bug B4).
    private func ownedWindowDidBecomeKey(_ owned: NSWindow) {
        let services = controller.services
        guard owned !== controller.window, services.windows.owner(of: owned) === controller else { return }
        services.windows.didActivate(controller)
        // A Chromium page window or a panel takes key but never main, and
        // AppKit does not hand main to a child's parent: a click into the page
        // of a cmux window that is not main would leave another cmux window
        // main, looking active while this one looks inactive. Main follows
        // the keyboard even when this window sits behind another one (the
        // palette over an explicit window).
        if let window = controller.window,
           ChildPageFocus.ownerTakesMain(ownedCanBecomeMain: owned.canBecomeMain, ownerIsMain: window.isMainWindow,
                               ownerCanBecomeMain: window.canBecomeMain) {
            window.makeMain()
        }
        publish(controller.focus.state.context)
        // The overlay host panel restores focus itself (`WindowOverlayHost.endModal`).
        guard owned is NSPanel, !(owned is OverlayHostPanel), owned.sheetParent == nil, !services.palette.owns(owned),
              overlayPanel == nil else { return }
        overlayPanel = owned
        controller.focus.send(.overlayOpened(.groupEditor))
        overlayPanelObserver = MainActorObservation(NSWindow.didResignKeyNotification, object: owned) { [weak self] in
            self?.overlayPanelDidResignKey()
        }
    }

    /// The bubble dismisses when it loses the keys.
    private func overlayPanelDidResignKey() {
        overlayPanelObserver = nil
        overlayPanel = nil
        controller.focus.send(.overlayClosed(.groupEditor))
    }

    /// A child window of this window (not one of our panels) became key: a
    /// Chromium page window, its docked DevTools, or a popup over a page.
    /// Only a click into a page is the user's choice.
    private func childWindowDidBecomeKey(_ child: NSWindow) {
        guard let window = controller.window, child !== window, !child.isChromiumBubbleWindow else { return }
        let devTools = paneShowingDevTools(window: child)
        let clicked = [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(NSApp.currentEvent?.type)
        let pane = paneShowingChildWindowPage(at: child.frame)
        let decision = ChildWindowKeyRule.decide(facts(of: child, in: window, clicked: clicked, overPane: pane != nil,
                                                       isDevTools: devTools != nil))
        switch decision {
        case .ignore:
            return
        case .devTools:
            guard let devTools else { return }
            // A click into a docked DevTools: the tools have the keyboard.
            pageFocus.replace(with: nil)
            focusedDevTools = devTools.tab
            controller.focus.responderDidChange(.devTools(pane: devTools.key), source: .mouse)
            if window.firstResponder !== window { FocusRoute(.system, "a child page window became key").moveKeyboard(in: window, to: nil) }
        case .unchosenPage:
            // A page window took the keys without a click: Chromium activated
            // it (a new tab's page, a page script) or AppKit restored key
            // after a panel or sheet. Not a choice: the model re-applies its
            // target, which takes the keys back unless the target is this
            // page (input-spec.md B7, B11, B13). A new page window can also be
            // key before the tracker places it over its pane (pane == nil).
            InputJournal.shared.append(window: controller.state.id, .page(tab: pane?.page.id.rawValue ?? "", focused: false,
                                                                          engine: "chromium-unchosen-key"))
            controller.focus.responderDidChange(.windowOrNone, source: .programmatic)
        case .chosenPage, .reapply:
            guard let pane else { return }
            focusedDevTools = nil
            pageFocus.replace(with: pane.page)
            InputJournal.shared.append(window: controller.state.id, .page(tab: pane.page.id.rawValue, focused: true, engine: "chromium-key"))
            // A click chose the page. Another owned window over a pane (an
            // extension popup) keeps the old rule: a key change that is not a
            // click re-applies the model.
            let chosen = decision == .chosenPage
            controller.focus.responderDidChange(chosen ? .content(pane: pane.key) : .windowOrNone, source: chosen ? .mouse : .programmatic)
            if window.firstResponder !== window { FocusRoute(.system, "a child page window became key").moveKeyboard(in: window, to: nil) }
        }
    }

    private func paneShowingDevTools(window child: NSWindow) -> (key: String, tab: any BrowserDevToolsHosting)? {
        for pane in controller.content?.panes.values.map({ $0 }) ?? [] {
            guard case .browser(let entry)? = pane.currentContent, let devTools = entry.tab as? any BrowserDevToolsHosting,
                  devTools.devToolsContains(window: child) else { continue }
            return (pane.paneKey, devTools)
        }
        return nil
    }

    private func paneShowingChildWindowPage(at frame: NSRect) -> (key: String, page: any BrowserTab)? {
        let center = NSPoint(x: frame.midX, y: frame.midY)
        for pane in controller.content?.panes.values.map({ $0 }) ?? [] {
            guard let page = pane.currentContent?.childWindowTab, page.presentation == .childWindow, let window = pane.view.window else { continue }
            let content = page.contentView
            let screenFrame = window.convertToScreen(content.convert(content.bounds, to: nil))
            if screenFrame.contains(center) { return (pane.paneKey, page) }
        }
        return nil
    }

    /// Only the active window publishes into the (app-wide) registry: at each machine context change and responder move
    /// (a page shown after its pane took the focus kept `webViewFocused` off before; BROWSER VIDEO 2026-11-02).
    private func publish(_ context: FocusState.Context) {
        let services = controller.services, registry = services.registry
        guard services.windows.active === controller else { return }
        let agentTab: String? = if context.agent, case .agentPage(_, let tab) = controller.focus.state.underlying { tab } else { nil }
        services.agentTabs.setCheckpointFocus(agentTab)
        var next = registry.context
        next.subtract(ActionContext.focusBits)
        if context.terminal { next.insert(.terminalFocused) }
        if context.browser { next.insert(.browserFocused) }
        if context.agent { next.insert(.agentPaneFocused) }
        if case .addressBar = controller.focus.state.resolved { next.insert(.omnibarFocused) } else if NewTabPage.editingOmnibar(in: controller.content) != nil { next.insert(.omnibarFocused) }
        // The same rule as `KeyRouter.keyContext`: the focused page's id (diff, markdown, code editor).
        switch services.keyRouter.focusedPage(in: controller)?.descriptor.id {
        case KeyRouter.diffPageID?: next.insert(.diffViewerFocused)
        case KeyRouter.markdownPageID?: next.formUnion(.markdown(readOnly: services.viewers.markdownPages.showsReadOnly(focusedIn: controller)))
        case KeyRouter.codeEditorPageID?: next.insert(.codeEditorFocused)
        default: break
        }
        // A web view has the keyboard (or had it below the palette): the Developer Tools set shows.
        next.remove(.webViewFocused)
        if WebInspectorTargets(appPages: DesignSettings.shared.pageDeveloperTools).target(in: controller) != nil { next.insert(.webViewFocused) }
        // The same rule as `KeyRouter.keyContext`: a terminal's TextBox has the keyboard.
        if controller.window?.firstResponder is TextBoxTextView { next.insert(.textBoxFocused) }
        // The same rule as `KeyRouter.keyContext`: a phone tab has the keyboard (the Simulator shortcuts).
        if services.keyRouter.focusesPhone(in: controller) { next.insert(.simulatorFocused) }
        // The same rule as `KeyRouter.keyContext`: the right sidebar's file explorer has the keyboard.
        if FileExplorerService.hasKeyboard(controller.window) { next.insert(.fileExplorerFocused) }
        // The Files tree follows the focused terminal's folder.
        services.fileExplorers.focusChanged(in: controller)
        services.projectActions.focusChanged()
        if registry.context != next { registry.context = next }
    }

    // MARK: Diagnostics

    /// The CEF page this window focused, for `debug.focus`.
    var focusedChildWindowPageID: String? { (pageFocus.page as? any BrowserTab)?.id.rawValue }
    /// Tests: the in-tree page this window focused last, whose kept focus ask is still live.
    var focusedInTreePageID: String? { inTreePage?.id.rawValue }
    /// Tests: a click into this window returned the keys while the page stayed focused.
    func noteOwnerClickReturnedKeys() { pageFocus.noteClickReturnedKeys() }

    /// The tab whose docked DevTools this window focused, for `debug.focus`.
    var focusedDevToolsTabID: String? { (focusedDevTools as? any BrowserTab)?.id.rawValue }
}
