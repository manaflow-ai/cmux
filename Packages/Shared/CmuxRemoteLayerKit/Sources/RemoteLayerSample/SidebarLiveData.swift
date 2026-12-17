import CmuxRemoteLayerKit
import Foundation

extension SidebarSnapshot {
    /// The rows `cmux agents snapshot` describes: every workspace by its name, the one the window shows selected, an
    /// agent's state as the row's mark (one that waits for the person wins over one that works) and the workspace's
    /// unread notifications as its count. Nil when the text is not a snapshot.
    ///
    /// The snapshot's fields are this cmux's command line's own (PROTOCOL.md, "Using cmux from a helper"): a field
    /// that is missing reads as nothing, never as an error.
    static func live(_ snapshot: CmuxJSON, chief: SidebarEntry) -> SidebarSnapshot? {
        guard let workspaces = snapshot["workspaces"].arrayValue else { return nil }
        func parents(_ list: String, _ parent: String) -> [String: String] {
            var map: [String: String] = [:]
            for item in snapshot[list].arrayValue ?? [] {
                if let id = item["id"].stringValue, let up = item[parent].stringValue { map[id] = up }
            }
            return map
        }
        let screens = parents("screens", "workspace_id"), panes = parents("panes", "screen_id")
        let tabs = parents("tabs", "pane_id"), terminals = parents("terminals", "tab_id")
        func workspace(ofTerminal terminal: String?) -> String? {
            terminal.flatMap { terminals[$0] }.flatMap { tabs[$0] }.flatMap { panes[$0] }.flatMap { screens[$0] }
        }
        var status: [String: SidebarStatus] = [:]
        for agent in snapshot["agents"].arrayValue ?? [] {
            guard let id = workspace(ofTerminal: agent["terminal_id"].stringValue) else { continue }
            switch agent["state"].stringValue {
            case "blocked": status[id] = .needsYou
            case "working" where status[id] != .needsYou: status[id] = .working
            default: break
            }
        }
        var unread: [String: Int] = [:]
        for notification in snapshot["notifications"].arrayValue ?? [] where notification["unread"].boolValue == true {
            if let id = workspace(ofTerminal: notification["terminal_id"].stringValue) { unread[id, default: 0] += 1 }
        }
        var selected: String?
        let rows: [SidebarEntry] = workspaces.compactMap { item in
            guard let id = item["id"].stringValue else { return nil }
            if item["focused"].boolValue == true { selected = id }
            return SidebarEntry(id: id, title: item["name"].stringValue ?? id, status: status[id] ?? .idle, unread: unread[id] ?? 0)
        }
        return SidebarSnapshot(chief: chief, workspaces: rows, selected: selected)
    }
}

/// The sidebar sample's rows from cmux itself, through `helper.cmux` (PROTOCOL.md, "Using cmux from a helper"): no
/// channel of its own. With access `see` or more it reads `cmux agents snapshot`; choosing a workspace runs
/// `cmux agents workspace select ID`, which cmux allows a `control` helper. Until the person gave access, and with a
/// cmux that offers none, it shows ``StaticSidebarData``'s made-up rows, so the sample still draws.
///
/// It reads again when access changes, when the sidebar gets the keyboard and after a choice.
/// TODO(helper-access): follow changes as they happen once `helper.cmux` has events (its design names
/// `helper.cmux.events(["workspace", "agent"])`; the branch merged here has `call` and `run` only), and open Chief
/// from its row (no command for it is settled; the row selects only here).
@MainActor
final class CmuxSidebarData: SidebarDataSource {
    private let fallback: StaticSidebarData
    private var live: SidebarSnapshot?
    private weak var cmux: RemoteLayerCmux?
    private var reading: Task<Void, Never>?
    var onChange: (() -> Void)?

    init(window: String?) {
        fallback = StaticSidebarData(window: window)
        fallback.onChange = { [weak self] in self?.onChange?() }
    }

    /// Whether the rows are cmux's (false: the made-up ones).
    var isLive: Bool { live != nil }

    var snapshot: SidebarSnapshot { live ?? fallback.snapshot }

    /// Reads from `cmux` from now on, whenever the person's access allows.
    func attach(_ cmux: RemoteLayerCmux) {
        self.cmux = cmux
        cmux.onAccess = { [weak self] _ in self?.refresh() }
        refresh()
    }

    /// Reads the rows again, off the main thread; the rows shown stay until the answer is here.
    func refresh() {
        reading?.cancel()
        guard let cmux, cmux.isAvailable, cmux.access >= .see else {
            reading = nil
            show(nil)
            return
        }
        // The one read in flight: a newer one, and the end of access, cancel it.
        reading = Task { [weak self, weak cmux] in
            guard let text = try? await cmux?.run("agents", "snapshot"), !Task.isCancelled, let self else { return }
            guard let json = CmuxJSON(json: Data(text.utf8)) else { return }
            self.show(SidebarSnapshot.live(json, chief: Self.chief))
        }
    }

    private static let chief = SidebarEntry(id: "chief", title: "Chief", status: .idle, unread: 0)

    private func show(_ next: SidebarSnapshot?) {
        guard next != live else { return }
        live = next
        onChange?()
    }

    func select(_ id: String) {
        guard var next = live, let cmux else {
            fallback.select(id)
            return
        }
        guard id == next.chief.id || next.workspaces.contains(where: { $0.id == id }) else { return }
        // The row shows chosen at once; cmux's answer, read after the command, has the last word.
        next.selected = id
        show(next)
        guard id != next.chief.id else { return }
        // Called from the person's click or key, as a change of what they look at must be.
        Task { [weak self, weak cmux] in
            _ = try? await cmux?.run("agents", "workspace", "select", id)
            self?.refresh()
        }
    }
}
