package import CmuxNextBrowser
package import Foundation

extension SignInBrowserRouting {
    /// Callbacks `TabContentCache` hands to ``reroute(_:to:closesImmediately:hooks:)`` so store-swap coordination
    /// lives here without growing `CmuxNextApp`.
    @MainActor
    package struct RerouteHooks {
        package let hasTab: @MainActor () -> Bool
        package let entry: @MainActor () -> BrowserEntry?
        package let setPending: @MainActor (Bool) -> Bool
        package let dropEntry: @MainActor () -> Void
        package let make: @MainActor (URL?) async throws -> (any BrowserTab)?
        package let install: @MainActor (_ page: any BrowserTab, _ hadOld: Bool) -> BrowserEntry?
        package let ready: @MainActor () -> Void

        package init(
            hasTab: @escaping @MainActor () -> Bool,
            entry: @escaping @MainActor () -> BrowserEntry?,
            setPending: @escaping @MainActor (Bool) -> Bool,
            dropEntry: @escaping @MainActor () -> Void,
            make: @escaping @MainActor (URL?) async throws -> (any BrowserTab)?,
            install: @escaping @MainActor (_ page: any BrowserTab, _ hadOld: Bool) -> BrowserEntry?,
            ready: @escaping @MainActor () -> Void
        ) {
            self.hasTab = hasTab
            self.entry = entry
            self.setPending = setPending
            self.dropEntry = dropEntry
            self.make = make
            self.install = install
            self.ready = ready
        }
    }

    package func forgetReroute(_ key: String) {
        queuedReroutes.removeValue(forKey: key)
    }

    /// Re-creates Chromium page `key` in another store while keeping the old page bound until the replacement
    /// installs (unless `closesImmediately` is true, e.g. agent rebuild). Rapid follow-up requests queue cleanly.
    package func reroute(_ key: String, to url: URL?, closesImmediately: Bool = false,
                         allowsMissingEntry: Bool = false, hooks: RerouteHooks) {
        guard hooks.hasTab() else { return }
        let current = hooks.entry()
        if let current {
            guard current.tab.engineKind == .cef else { return }
        } else if !allowsMissingEntry {
            return
        }
        guard hooks.setPending(true) else {
            let existing = queuedReroutes[key]
            queuedReroutes[key] = (url: url, closesImmediately: closesImmediately || (existing?.closesImmediately ?? false))
            return
        }
        let previousState = current?.effectiveState ?? BrowserTabState()
        let held = Self.heldAddress(url: url, previous: previousState)
        let carriedChrome = (held?.url?.host()?.lowercased() == previousState.url?.host()?.lowercased())
            ? (current?.tab.pageChromeARGB ?? current?.state.lastSiteChromeARGB) : nil
        if closesImmediately { hooks.dropEntry() }
        let expectedOld = closesImmediately ? nil : current
        // task-owner: one store reroute for `key`; ends once the replacement page is installed or dropped.
        Task { [weak self] in
            defer {
                _ = hooks.setPending(false)
                if let self, let next = queuedReroutes.removeValue(forKey: key) {
                    reroute(key, to: next.url, closesImmediately: next.closesImmediately,
                            allowsMissingEntry: closesImmediately || next.closesImmediately, hooks: hooks)
                }
            }
            guard let self else { return }
            await replace(for: key, url: url, tabExists: hooks.hasTab) {
                guard let page = try await hooks.make(url) else { throw CancellationError() }
                return page
            } install: { [weak self] page in
                guard let self else { page.close(); return }
                if queuedReroutes[key] != nil || (!closesImmediately && hooks.entry() !== expectedOld) {
                    page.close()
                    return
                }
                let old = closesImmediately ? nil : hooks.entry()
                let sameHost = held?.url?.host()?.lowercased() == previousState.url?.host()?.lowercased()
                if let carriedChrome, page.pageChromeARGB == nil { page.seedPageChromeARGB(carriedChrome) }
                if let old { BrowserChromeTabState.seedReroutePage(page, from: old.tab, sameHost: sameHost) }
                guard let installed = hooks.install(page, old != nil) else {
                    page.close()
                    return
                }
                if let carriedChrome { installed.state.rememberSiteChrome(carriedChrome, for: held?.url) }
                if let old { installed.state.carryPresentation(from: old, targetURL: held?.url) }
                if let held {
                    installed.state.holdAddress(whileWaking: held)
                    installed.state.onPageURLChange?(held.url)
                }
                let handoff = held != nil ? old.map { BrowserPageSwapHandoff(outgoing: $0) } : nil
                installed.state.pendingPageSwap = handoff
                hooks.ready()
                if let handoff { handoff.closeIfUnclaimed() } else { old?.close() }
            }
        }
    }

    private static func heldAddress(url: URL?, previous: BrowserTabState) -> BrowserTabState? {
        guard let url, !BrowserNewTabPage.isNewTabPage(url) else { return nil }
        if previous.url == url, previous.loadError == nil, previous.processExit == nil { return previous }
        return BrowserTabState(url: url, title: nil, security: BrowserTabStateMachine.security(for: url))
    }
}
