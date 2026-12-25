import CmuxNextBrowserCore
import CmuxNextBrowserAutomation
import CmuxNextCompat
import Foundation

/// What was last sent in `tab.access` for a tab: resent when the page URL
/// or the access changes.
struct AccessKey: Hashable {
    var url: String
    var access: ProviderTabAccess
}

extension BrowserHostProvider {
    /// Starts following the source's tabs for the link (``ProviderTabSource/followTabs(_:)``): takes every listed
    /// tab now, then each change as the source reports it (``applyTabs(_:)``). Once per link: the source observes
    /// each tab on its own, so nothing is observed for the provider while no host is linked.
    func followTabs() {
        observation += 1
        tabSource?.stopFollowingTabs()
        let listed = tabSource?.followTabs { [weak self] delta in self?.applyTabs(delta) } ?? []
        following = tabSource != nil
        takeTabs(listed)
    }

    /// The listed tabs in list order: a pass over every tab (hello, `sendTabChanges`, tests), never per change.
    var latestTabs: [ProviderTab] {
        latest.values.sorted { latestOrder[$0.targetID, default: 0] < latestOrder[$1.targetID, default: 0] }
    }

    /// Stops following (the link dropped) and forgets the tabs: the next link reads them again.
    func stopFollowingTabs() {
        guard following else { return }
        following = false
        tabSource?.stopFollowingTabs()
        latest = [:]
        latestOrder = [:]
        latestAccess = [:]
    }

    /// Every listed tab now, in list order: the tabs as the host should know them after a pass over the whole list.
    private func takeTabs(_ listed: [ProviderListedTab]) {
        latest = [:]
        latestOrder = [:]
        latestAccess = [:]
        nextOrder = 0
        for entry in listed { take(entry) }
    }

    /// One listed tab's facts now (and its access: the source's, else the access source's for a CEF tab).
    private func take(_ entry: ProviderListedTab) {
        let tab = entry.tab
        latest[tab.targetID] = tab
        if latestOrder[tab.targetID] == nil {
            latestOrder[tab.targetID] = nextOrder
            nextOrder += 1
        }
        latestAccess[tab.targetID] = tab.engine == .cef ? entry.access ?? accessSource?.access(forTab: tab.targetID) : nil
    }

    /// A change the followed source reported: the tabs that came or changed, then the ones that left. O(tabs of the
    /// change): one page's title or load names that one tab, whatever the session holds.
    func applyTabs(_ delta: ProviderTabDelta) {
        guard following else { return }
        // Each reported tab is counted (``ObservationWork``): one tab's change reports that tab only.
        ObservationWork.visited(delta.changed.count + delta.gone.count, "BrowserHostProvider.tabs")
        for entry in delta.changed { take(entry) }
        for targetID in delta.gone {
            latest[targetID] = nil
            latestOrder[targetID] = nil
            latestAccess[targetID] = nil
        }
        guard connection != nil else { return }
        for entry in delta.changed {
            sendListed(entry.tab)
            announced[entry.tab.targetID] = entry.tab
        }
        sendCreatedWaiting()
        for targetID in delta.gone where announced[targetID] != nil {
            announced[targetID] = nil
            send(.event(name: "tab.gone", payload: .object(["targetId": .string(targetID)])))
            tabGone(targetID)
        }
        for entry in delta.changed { sendAccess(of: entry.tab) }
    }

    /// The listed tabs `targetIDs` changed a fact that is not observable (shown or hidden, the page under the tab):
    /// reads those tabs only and sends what changed for them, in list order. No read of another tab: a tab switch
    /// names two tabs, whatever the session holds. A full pass here ran 2 times in the turn of each switch between
    /// two tabs of a pane (TAB SWITCH TAIL 2, 2026-11-10: 516 pages read and compared and the access of 258
    /// Chromium pages asked, each time, at 826 workspaces). A tab that the list does not hold yet, or no longer
    /// holds, is left to the source's report of the list (`applyTabs`).
    func readTabs(_ targetIDs: Set<String>) { // perf-hot: 0.1ms tab-switch (every show and hide of a tab)
        guard following, let tabSource else { return }
        for targetID in targetIDs.filter({ latest[$0] != nil }).sorted(by: { latestOrder[$0, default: 0] < latestOrder[$1, default: 0] }) {
            guard let tab = tabSource.providerTab(targetID) else { continue }
            latest[targetID] = tab
            latestAccess[targetID] = tab.engine == .cef ? accessSource?.access(forTab: targetID) : nil
            guard connection != nil else { continue }
            sendListed(tab)
            announced[targetID] = tab
            sendAccess(of: tab)
        }
    }

    /// A change that names no tab (`refreshTabs()`): with a link, every listed tab read again and compared with what
    /// the host knows (the first follow of a link reads them all).
    func readAllTabs() {
        guard connection != nil else { return }
        guard following, let tabSource else {
            followTabs()
            return sendTabChanges()
        }
        observation += 1
        let tabs = tabSource.providerTabs
        takeTabs(tabs.map { ProviderListedTab(tab: $0, access: nil) })
        sendTabChanges()
    }

    /// Sends `tab.announced`, `tab.navigated` (main frame) and `tab.gone`
    /// for the difference against what the host knows, then `tab.access`
    /// for every CEF tab whose URL or access changed. A pass over every tab: for a new link and `refreshTabs()`.
    func sendTabChanges() {
        guard connection != nil else { return }
        let tabs = latestTabs
        for tab in tabs { sendListed(tab) }
        let left = announced.keys.filter { latest[$0] == nil }
        for tab in tabs { announced[tab.targetID] = tab }
        // A popup reported before its announce left (`reportTabCreated`): its event follows the announce of this
        // pass, in report order, and goes before the `tab.gone` below, so also a popup whose opener leaves in the
        // pass that announces it is reported (the host still knows the opener here; CDP's `Target.targetCreated`
        // names its opener the same way, alive or not).
        sendCreatedWaiting()
        for targetID in left {
            announced[targetID] = nil
            send(.event(name: "tab.gone", payload: .object(["targetId": .string(targetID)])))
            tabGone(targetID)
        }
        for tab in tabs { sendAccess(of: tab) }
    }

    /// Popups reported before the child's announce (`createdWaiting`): each whose child the host now knows goes out
    /// (`tab.created`), in report order. One ends when the host no longer knows its opener, or when its tab will not
    /// be announced (closed, moved to incognito).
    private func sendCreatedWaiting() {
        guard !createdWaiting.isEmpty else { return }
        var waiting: [(child: String, opener: String)] = []
        for entry in createdWaiting where announced[entry.opener] != nil {
            if let tab = announced[entry.child] {
                sendTabCreated(tab, openerTargetID: entry.opener)
            } else if tabSource?.isDrivable(entry.child) == true {
                waiting.append(entry)
            }
        }
        createdWaiting = waiting
    }

    /// Sends what changed for one listed tab against what the host knows of it: `tab.announced`, and
    /// `tab.navigated` for a new main-frame URL.
    private func sendListed(_ tab: ProviderTab) {
        guard let old = announced[tab.targetID] else {
            return send(.event(name: "tab.announced", payload: Self.announcePayload(tab)))
        }
        var same = old
        same.url = tab.url
        if same != tab { send(.event(name: "tab.announced", payload: Self.announcePayload(tab))) }
        if old.url != tab.url {
            // No frameId: the host reads an absent frameId as the main frame.
            send(.event(name: "tab.navigated", payload: .object(["targetId": .string(tab.targetID), "url": .string(tab.url)])))
        }
    }

    /// Sends `tab.access` for a CEF tab whose URL or access changed.
    private func sendAccess(of tab: ProviderTab) {
        guard tab.engine == .cef, let access = latestAccess[tab.targetID] else { return }
        let key = AccessKey(url: tab.url, access: access)
        guard accessSent[tab.targetID] != key else { return }
        accessSent[tab.targetID] = key
        send(.tabAccess(targetID: tab.targetID, extensionHostAccess: access.extensionHostAccess,
                        userOverride: access.userOverride, extensions: access.extensions))
    }

    /// A page of tab `openerTargetID` opened tab `targetID` (a link with a
    /// new-tab target, window.open). The host learns the tab first
    /// (`tab.announced`), then `tab.created` with its opener, so a session's
    /// `waitForEvent("popup")` fires and its calls on the new tab find it.
    /// The tab list can follow the store later than this call (the app's is
    /// one main-actor turn behind): a child the source will announce
    /// (`ProviderTabSource.isDrivable`) waits in `createdWaiting`, and its
    /// event leaves with its announce, in any order of the two, also when
    /// its opener leaves the list in that pass. The opener not announced now,
    /// or a child that is never announced (incognito, another machine's):
    /// nothing goes out.
    public func reportTabCreated(targetID: String, openerTargetID: String) {
        guard connection != nil, announced[openerTargetID] != nil else { return }
        guard let tab = announced[targetID] else {
            createdWaiting.removeAll { $0.child == targetID }
            if tabSource?.isDrivable(targetID) == true { createdWaiting.append((targetID, openerTargetID)) }
            return
        }
        sendTabCreated(tab, openerTargetID: openerTargetID)
    }

    private func sendTabCreated(_ tab: ProviderTab, openerTargetID: String) {
        send(.event(name: "tab.created", payload: .object([
            "targetId": .string(tab.targetID), "openerTargetId": .string(openerTargetID), "url": .string(tab.url),
        ])))
    }

    /// A tab left the app: its relay and per-tab state end.
    private func tabGone(_ targetID: String) {
        if relays[targetID] != nil { endRelay(targetID, answering: true) }
        accessSent[targetID] = nil
        calledTargets.remove(targetID)
        if leases[targetID] != nil { leases.removeValue(forKey: targetID); notifyLease(targetID, nil) }
        onTabGone?(targetID)
    }

    static func announcePayload(_ tab: ProviderTab) -> DriverJSON {
        var fields: [String: DriverJSON] = [
            "targetId": .string(tab.targetID), "engine": .string(tab.engine.rawValue), "workspace": .string(tab.workspace),
            "profile": .string(tab.profile), "url": .string(tab.url), "title": .string(tab.title), "visible": .bool(tab.visible),
        ]
        if tab.inputScale != 1 { fields["inputScale"] = .number(tab.inputScale) }
        if tab.touch { fields["touch"] = .bool(true) }
        if tab.incognito { fields["incognito"] = .bool(true) }
        return .object(fields)
    }
}
