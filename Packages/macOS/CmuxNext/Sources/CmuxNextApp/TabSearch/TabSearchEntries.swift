import CmuxNextControl; import CmuxNextPalette; import Foundation

/// Search Tabs entries from a control snapshot: one pure mapping shared by
/// the palette page (from a topology built now) and `tabs.search` (from the
/// published snapshot, off the main actor).
nonisolated enum TabSearchEntries {
    static func entries(_ topology: ControlTopology, _ facts: ControlTabSearchFacts) -> [TabSearchEntry] {
        // Layout order: windows in order, each window's workspaces in order,
        // then workspaces no window lists.
        var placement = [String: (rank: Int, windowIndex: Int)](minimumCapacity: topology.workspaces.count)
        for (index, window) in topology.windows.enumerated() {
            let base = index * 10_000
            for (pos, ws) in window.workspaceIDs.enumerated() where placement[ws] == nil { placement[ws] = (base + pos, index) }
        }
        let windowCount = topology.windows.count
        let windowTitles: [String] = windowCount > 1 ? (1...windowCount).map(TabSearchAppStrings.window) : []
        var ranked: [(rank: Int, windowIndex: Int, workspace: ControlWorkspaceInfo)] = []
        ranked.reserveCapacity(topology.workspaces.count)
        var openCount = 0
        for (offset, ws) in topology.workspaces.enumerated() {
            for screen in ws.screens { for pane in screen.panes { openCount += pane.tabs.count } }
            let placed = placement[ws.id]
            ranked.append((placed?.rank ?? (Int.max / 2 + offset), placed?.windowIndex ?? -1, ws))
        }
        ranked.sort { $0.rank < $1.rank }
        var machineNames = [String: String](minimumCapacity: topology.sessions.count)
        for session in topology.sessions where machineNames[session.id] == nil { machineNames[session.id] = session.machineName ?? session.machineID }
        let current = topology.focus.tabID, hasClosing = !facts.closing.isEmpty, hasTitles = !facts.titles.isEmpty, hasLastActive = !facts.lastActive.isEmpty
        var entries: [TabSearchEntry] = []
        entries.reserveCapacity(openCount + facts.closed.count)
        for item in ranked {
            let ws = item.workspace
            let machine = (!machineNames.isEmpty ? ws.sessionID.flatMap { machineNames[$0] } : nil)
            let window = (windowCount > 1 && item.windowIndex >= 0) ? windowTitles[item.windowIndex] : nil
            for screen in ws.screens {
                for pane in screen.panes {
                    for tab in pane.tabs {
                        if hasClosing && facts.closing.contains(tab.id) { continue }
                        entries.append(TabSearchEntry(
                            id: tab.id, kind: kind(tab.kind), title: (hasTitles ? facts.titles[tab.id] : nil) ?? tab.title, url: tab.url, cwd: tab.cwd, process: tab.agent,
                            workspaceID: ws.id, workspaceTitle: ws.name, windowTitle: window, machine: machine,
                            order: entries.count, state: .open(isCurrent: tab.id == current, lastActive: hasLastActive ? facts.lastActive[tab.id] : nil)))
                    }
                }
            }
        }
        for (index, record) in facts.closed.enumerated() {
            entries.append(TabSearchEntry(id: record.id, kind: record.kind == "browser" ? .browser : .terminal, title: record.title, url: record.url,
                                          cwd: record.cwd, workspaceTitle: record.workspaceTitle, machine: record.machine, order: index,
                                          state: .closed(closedAt: record.closedAt), isAvailable: record.isAvailable))
        }
        return entries
    }

    private static func kind(_ kind: String) -> TabSearchEntry.Kind {
        switch kind { case "terminal": .terminal; case "browser": .browser; case "remote-terminal": .remoteTerminal; default: .other }
    }
}
