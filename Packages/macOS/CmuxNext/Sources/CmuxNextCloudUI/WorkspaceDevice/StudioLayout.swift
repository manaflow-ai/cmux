import Foundation
import CmuxNextDaemon

package nonisolated enum StudioKind: String, Codable { case chat, terminal, browser }
package nonisolated enum StudioMode: String, Codable, CaseIterable {
    case chat, terminal, both
    var title: String {
        switch self {
        case .chat: "Chat"
        case .terminal: "Terminal"
        case .both: "Chat and Terminal"
        }
    }
}

package nonisolated enum StudioAgent: String, Codable, CaseIterable {
    case codex, claude, opencode, pi, agy
    var title: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude Code"
        case .opencode: "OpenCode"
        case .pi: "Pi"
        case .agy: "Antigravity"
        }
    }
}

nonisolated enum StudioKey {
    static func make() -> String { UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "") }
    static func valid(_ key: String) -> Bool {
        key.utf8.count == 32 && key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    static func id(_ resource: String) -> String? {
        guard resource.hasPrefix("tab_"), valid(String(resource.dropFirst(4))) else { return nil }
        return String(resource.dropFirst(4))
    }
}

nonisolated struct StudioPreferences: Codable {
    var mode = StudioMode.terminal
    var agent = StudioAgent.codex
    var warm = true
    var preferCloud: Bool?
    var template = ""
    var previews = 3
}

nonisolated struct StudioSubmission: Codable {
    var id: String
    var text: String
    var agent: StudioAgent
    var model: String
    var effort: String
    var mode: String
}

/// Only the layout, options, drafts and delivery receipts live on this Mac.
/// Transcript pages, approval capabilities and preview credentials never go here.
nonisolated struct StudioTab: Codable {
    var id: String
    var kind: StudioKind
    var agent: StudioAgent
    var model = ""
    var effort = ""
    var mode = ""
    var draft = ""
    var pending: StudioSubmission?
    var address = ""
    var label = ""
    var pinned = false
    var sent = false
    var key: String { "tab_" + id }

    init(_ kind: StudioKind, id: String = StudioKey.make(), agent: StudioAgent) {
        self.kind = kind
        self.id = id
        self.agent = agent
    }
}

nonisolated struct StudioPane: Codable {
    var id = StudioKey.make()
    var tabs: [StudioTab]
    var selection: String
    var down = false
    var fraction = 0.5
    var key: String { "pane_" + id }
    init(_ tab: StudioTab, down: Bool = false) {
        tabs = [tab]
        selection = tab.id
        self.down = down
    }
}

nonisolated struct StudioWork: Codable {
    var id: String
    var title = ""
    var name = ""
    var template: String
    var panes: [StudioPane]
    var focused = ""
    var key: String { "ws_" + id }
    var caption: String { !title.isEmpty ? title : !name.isEmpty ? name : (panes.first?.tabs.first?.kind == .chat ? "New Chat" : "New Workspace") }
}

nonisolated struct StudioClosed: Codable {
    var work: StudioWork
    var position: Int
    var tabs: Set<String>
    var window: String?
    var at: UInt64?
    var token: String?
    /// Older saves only have a position for the workspace. Keep the original
    /// tab positions as well, without copying the drafts of open siblings.
    var tabPositions: [String: Int]?
}

nonisolated struct StudioLayout: Codable {
    var version = 1
    var preferences = StudioPreferences()
    var works: [StudioWork] = []
    var closed: [StudioClosed] = []

    /// Older layouts could leave stale focus after closing the selected tab.
    /// Only repair references. Empty panes and identity collisions still fail.
    static func restoring(_ text: String) -> StudioLayout? {
        guard var saved = try? JSONDecoder().decode(StudioLayout.self, from: Data(text.utf8)) else { return nil }
        for w in saved.works.indices {
            var work = saved.works[w]
            if !work.panes.contains(where: { $0.id == work.focused }), let first = work.panes.first {
                work.focused = first.id
            }
            for p in work.panes.indices {
                let pane = work.panes[p]
                if !pane.tabs.contains(where: { $0.id == pane.selection }), let first = pane.tabs.first {
                    work.panes[p].selection = first.id
                }
            }
            saved.works[w] = work
        }
        return saved.validated() ? saved : nil
    }

    func validated() -> Bool {
        guard version == 1, (1...12).contains(preferences.previews) else { return false }
        var keys = Set<String>()
        for work in works {
            guard StudioKey.valid(work.id), keys.insert(work.id).inserted, !work.panes.isEmpty, work.panes.count <= 64,
                  work.panes.contains(where: { $0.id == work.focused }) else { return false }
            for pane in work.panes {
                guard StudioKey.valid(pane.id), keys.insert(pane.id).inserted,
                      pane.tabs.contains(where: { $0.id == pane.selection }) else { return false }
                for tab in pane.tabs {
                    guard valid(tab), keys.insert(tab.id).inserted else { return false }
                }
            }
        }
        for record in closed {
            guard StudioKey.valid(record.work.id), (1...64).contains(record.work.panes.count),
                  record.token.map(StudioKey.valid) ?? true else { return false }
            var panes = Set<String>()
            var tabs = Set<String>()
            for pane in record.work.panes {
                guard StudioKey.valid(pane.id), panes.insert(pane.id).inserted else { return false }
                for tab in pane.tabs {
                    guard valid(tab), keys.insert(tab.id).inserted else { return false }
                    tabs.insert(tab.id)
                }
            }
            guard !tabs.isEmpty, tabs == record.tabs else { return false }
        }
        return true
    }

    private func valid(_ tab: StudioTab) -> Bool {
        StudioKey.valid(tab.id) && (tab.pending.map { tab.kind == .chat && StudioKey.valid($0.id) } ?? true)
    }
}

/// Handles are daemon-local and below the provisional range. Resource IDs
/// survive a restart. Neither local shell IDs nor a process id are consulted.
@MainActor final class StudioProjection {
    private var next: UInt64 = 1 << 46
    private var handles = [String: UInt64]()
    private var revision: UInt64 = 0

    func handle(_ key: String) -> UInt64 {
        if let handle = handles[key] { return handle }
        next += 1
        handles[key] = next
        return next
    }

    func snapshot(_ work: StudioWork, title: (StudioTab) -> String) -> WorkspaceSnapshot {
        let panes = work.panes.map { pane in
            let tabs = pane.tabs.map { tab in
                let surface = SurfaceID(rawValue: handle(tab.key))
                let resource = ResourceID(rawValue: tab.key)
                var result: TabSnapshot
                switch tab.kind {
                case .terminal:
                    result = TabSnapshot(surface: surface, tabResourceID: resource, kind: .pty, title: title(tab))
                case .chat:
                    result = TabSnapshot(surface: surface, tabResourceID: resource, kind: .conversation, title: title(tab), browserRenderer: "frontend")
                case .browser:
                    result = TabSnapshot(surface: surface, tabResourceID: resource, kind: .browser, title: title(tab), url: tab.address, browserRenderer: "frontend", browserEngine: "webkit")
                }
                result.pinned = tab.pinned
                return result
            }
            var record = PaneSnapshot(id: PaneID(rawValue: handle(pane.key)), resourceID: ResourceID(rawValue: pane.key), tabs: tabs)
            record.activeTab = pane.tabs.firstIndex(where: { $0.id == pane.selection }) ?? 0
            return record
        }
        let focus = work.panes.firstIndex(where: { $0.id == work.focused }) ?? 0
        var node: LayoutNode = .leaf(panes[panes.count - 1].id)
        for i in work.panes.indices.dropLast().reversed() {
            let pane = work.panes[i]
            node = .split(id: nil, resourceID: nil, direction: pane.down ? .down : .right,
                          ratio: min(0.95, max(0.05, pane.fraction)), a: .leaf(panes[i].id), b: node)
        }
        let screenKey = "screen_" + work.id
        let screen = ScreenSnapshot(id: ScreenID(rawValue: handle(screenKey)), resourceID: ResourceID(rawValue: screenKey),
                                    active: true, activePane: panes[focus].id, layout: node, panes: panes)
        let workspace = WorkspaceSnapshot(id: WorkspaceHandle(rawValue: handle(work.key)), key: WorkspaceKey(rawValue: work.key),
                                          name: work.caption, nameSource: .user, screens: [screen])
        return workspace
    }

    func publish(_ layout: StudioLayout, scope: String, into store: DaemonStore,
                 adopting prepared: WorkspaceModel? = nil, title: (StudioTab) -> String) {
        revision &+= 1
        let works = layout.works.compactMap { work -> WorkspaceSnapshot? in
            guard !work.panes.isEmpty else { return nil }
            return snapshot(work, title: title)
        }
        let tree = DaemonTree(registryID: scope, workspaceRevision: revision, paneRevision: revision,
                              terminalRevision: revision, workspaces: works)
        store.apply(snapshot: tree, adopting: prepared)
    }
}
