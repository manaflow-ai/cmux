import AppKit

/// Keys Chromium is about to give a page (``cefKeyCallback``), or that a page left unhandled: the
/// host's shortcuts first, and each key down the person's gesture on the page it is routed to.
extension CEFRuntime {
    /// App content shortcuts first (through the host's key router, which
    /// also runs extension shortcuts), then, for Option chords the router
    /// does not see, the profile's extension shortcuts (`chrome.commands`),
    /// which Chromium would dispatch from the Chromium toolbar cmux hides.
    func routeKey(_ event: NSEvent, browser: Int32) -> Bool {
        guard event.type == .keyDown, tabsByBrowser[browser] != nil else { return false }
        let handledByHost = routeKeyToHost(event, browser: browser)
        // The key's gesture goes to the page Chromium routes it to (never the window's middle, #66860).
        windowRequests.linkClicks.recordKey(on: browser, delivered: !handledByHost, byPerson: windowRequests.linkClicks.isPerson(event))
        return handledByHost
    }

    private func routeKeyToHost(_ event: NSEvent, browser: Int32) -> Bool {
        guard let tab = tabsByBrowser[browser] else { return false }
        // A paste is about to reach the page: a cmux page records it first (`pagePasted`). A picture
        // the pasteboard holds as TIFF only gets its PNG first, off the main thread, and the same key
        // goes on once it is there: Chromium's own TIFF to PNG encode held the page 300 ms and more
        // for a 5K screenshot (#41016). It goes on only where it was pressed: the person who moved
        // to another window or field meanwhile does not get the paste there.
        if Self.isPaste(event), tab.pagePasted != nil, let window = event.window {
            let responder = window.firstResponder
            if pastedImagePNG.hold(resume: { _ in
                guard window.isKeyWindow, window.firstResponder === responder else { return }
                NSApp.sendEvent(event)
            }) { return true }
        }
        if Self.isPaste(event) { tab.pagePasted?() }
        if !event.modifierFlags.isDisjoint(with: [.command, .control]), let router = tab.keyRouter,
           router.browserTab(tab, keyEquivalent: event) == .handledByHost {
            return true
        }
        // Paste and Match Style in a cmux page, when no shortcut the person bound to its key took it first.
        if ChromiumPasteAndMatchStyleRoute().takesKey(event, in: event.window) { return true }
        guard !event.modifierFlags.isDisjoint(with: [.command, .control, .option]),
              tab.keyRouter?.pageOwnsAllKeys(tab) != true else { return false }
        let store = extensionStores.readyStore(for: tab.profileID)
        guard let command = store.command(matching: event) else { return false }
        tab.mayHaveUserActivation = true // the extension's event carries the gesture, and may pass it on to the page
        return store.run(command, in: tab)
    }

    /// Whether `event` is Cmd-V (Paste): Command alone of the chord modifiers (Caps Lock aside).
    /// Cmd-Shift-V is Paste and Match Style, plain text only.
    nonisolated static func isPaste(_ event: NSEvent) -> Bool {
        event.type == .keyDown && event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command
            && event.charactersIgnoringModifiers?.lowercased() == "v"
    }

    /// The page left a Command or Control chord unhandled: the host runs the shortcut it held
    /// back for the page (Find after a page without its own search), else Chromium goes on.
    func routeUnhandledKey(_ event: NSEvent, browser: Int32) -> Bool {
        guard event.type == .keyDown, !event.modifierFlags.isDisjoint(with: [.command, .control]),
              let tab = tabsByBrowser[browser], let router = tab.keyRouter else { return false }
        // An in-tree page's key that nobody here takes goes on to Chromium, whose fork hands it to the main menu (fork
        // API 39, cef#48 one window, ChromeBrowserWebContentsDelegate::HandleKeyboardEvent).
        return router.browserTab(tab, unhandledKeyEquivalent: event)
    }

    func routeDevToolsKey(_ event: NSEvent, inspected browser: Int32) -> Bool {
        guard event.type == .keyDown, !event.modifierFlags.isDisjoint(with: [.command, .control]),
              let tab = tabsByBrowser[browser], let router = tab.keyRouter else { return false }
        return router.browserTab(tab, devToolsKeyEquivalent: event) == .handledByHost
    }
}
