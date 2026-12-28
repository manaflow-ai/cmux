import CmuxNextBridge

// Neighbor tabs (`browser.keepNeighborTabsAwake`, plans/cmux-next/neighbor-tabs-DESIGN.md):
// each pane tells hibernation its strip order and shown tab, so the tabs
// beside it stay awake and a nearby switch shows a live page.
extension PaneController {
    /// Reports this pane's tab order and shown tab (none while the pane is off screen).
    func noteNeighbors() {
        guard let hibernation = services.cache.hibernation else { return }
        hibernation.paneDidChange(ObjectIdentifier(self), order: orderedIDs.map(\.rawValue), selected: isVisible ? currentTabKey : nil)
        if isVisible, !isSuspended, !isGuestView, let key = currentTabKey, pane.tabs.count > 1, let window = services.windows.controller(for: state?.id ?? ""), window.focus.state.pane == paneKey { window.prewarm.noteSelected(key, order: pane.tabs.map(\.id)) } // a tab step's neighbors attach ahead once it rests
    }

    /// The pointer moved onto tab `id` in this pane's strip (nil: off every tab): after the hover dwell
    /// (`HoverWakeIntent.dwell`, 100 ms) a hidden page wakes, and a tab with no content yet loads.
    func noteHover(_ id: StripTabID?) {
        let key = id?.rawValue == currentTabKey ? nil : id?.rawValue
        if let window = state.flatMap({ services.windows.controller(for: $0.id) }) {
            window.sidebar.noteHoverTab(key)
        } else {
            services.cache.hibernation?.noteHover(key)
        }
        hoverLoad.note(key.map { .tab($0) })
    }

    /// The pointer rested on tab `key`: makes its content hidden when it has none yet (a tab restored at launch or
    /// opened in the background), so its click shows it ready ("just hovering on tab should immediately load the tab").
    /// Never a New Tab page that a key opened: it has nothing to load, and it gets a page view at its show (`AgentTabStore.idlePage`).
    func loadOnHover(_ key: String) {
        guard key != currentTabKey else { return }
        warmAhead(key)
        services.windows.controller(for: state?.id ?? "")?.prewarm.stripRest(on: key, order: pane.tabs.map(\.id)) // the tabs beside it attach ahead
    }

    /// Makes `key`'s content hidden when it has none yet, so its show presents it at once (a strip hover, a workspace
    /// warm-up: plans/cmux-next/workspace-prewarm-DESIGN.md). The shown tab only while this pane draws nothing (a parked
    /// workspace's, whose terminal surface the warm set's LRU may have let go). Returns whether it made something.
    @discardableResult
    func warmAhead(_ key: String) -> Bool {
        guard key != currentTabKey || isSuspended, existingContent(for: key) == nil, !isGuestView, let tab = pane.tabs.first(where: { $0.id == key }), tab.loadsAheadOnHover else { return false }
        if tab.kind != .conversation { return content(for: key) != nil }
        guard services.launchReveal.isReady(.pane), !services.agentTabs.isNewTabPage(key, machine: daemon.machineID) else { return false }
        return services.agentTabs.view(for: key, machine: daemon.machineID) != nil
    }
}
