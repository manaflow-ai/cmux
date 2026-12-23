import CmuxRemoteLayerKit
import Foundation

extension SidebarSnapshot {
    /// The rows `snapshot.get` describes for the cmux window `window` (its `key`; nil: the one with the keyboard): the
    /// workspaces its sidebar lists, in their order, by name, the one it shows selected, an agent's state as the row's
    /// mark (one that waits for the person wins over one that works) and the unread count. The home workspace is the
    /// Chief row, as in cmux's own sidebar, not a row of its own. Nil when `reply` is not a snapshot or has no such window.
    ///
    /// The snapshot's fields are this cmux's control methods' own (PROTOCOL.md, "Using cmux from a helper"): a field
    /// that is missing reads as nothing, never as an error.
    static func live(_ reply: CmuxJSON, window: String?, chief: SidebarEntry) -> SidebarSnapshot? {
        let topology = reply["topology"]
        guard let windows = topology["windows"].arrayValue,
              let shown = windows.first(where: { window == nil ? $0["key_window"].boolValue == true : $0["key"].stringValue == window })
        else { return nil }
        var workspaces: [String: CmuxJSON] = [:]
        for workspace in topology["workspaces"].arrayValue ?? [] {
            if let id = workspace["id"].stringValue { workspaces[id] = workspace }
        }
        let listed = shown["listed_workspaces"].arrayValue ?? shown["workspaces"].arrayValue ?? []
        var chief = chief
        let home = listed.lazy.compactMap(\.stringValue).first { workspaces[$0]?["kind"].stringValue == "home" }
        let rows: [SidebarEntry] = listed.compactMap { item in
            guard let id = item.stringValue, let workspace = workspaces[id] else { return nil }
            let states = (workspace["screens"].arrayValue ?? []).flatMap { $0["panes"].arrayValue ?? [] }
                .flatMap { $0["tabs"].arrayValue ?? [] }.compactMap { $0["agent_state"].stringValue }
            let status: SidebarStatus = states.contains("blocked") ? .needsYou : states.contains("working") ? .working : .idle
            return SidebarEntry(id: id, title: workspace["title"].stringValue ?? workspace["name"].stringValue ?? id, status: status,
                                unread: workspace["unread"].intValue ?? 0)
        }
        if let row = rows.first(where: { $0.id == home }) { (chief.status, chief.unread) = (row.status, row.unread) }
        let selected = shown["workspace"].stringValue
        return SidebarSnapshot(chief: chief, workspaces: rows.filter { $0.id != home },
                               selected: selected != home && rows.contains { $0.id == selected } ? selected : chief.id, home: home)
    }
}

/// The sidebar sample's rows from cmux itself, through `helper.cmux` (PROTOCOL.md, "Using cmux from a helper"): no
/// channel of its own. With access `see` or more it reads `snapshot.get`; with `control` it also follows cmux's
/// `workspace.changed` events, so the list and the selected row keep up with cmux's shortcuts and menus, and a row runs
/// the action cmux's own sidebar does. Until the person gave access, and with a cmux that offers none, it shows
/// ``StaticSidebarData``'s made-up rows, so the sample still draws.
@MainActor
final class CmuxSidebarData: SidebarDataSource {
    private let window: String?
    private let fallback: StaticSidebarData
    private var live: SidebarSnapshot?
    private weak var cmux: RemoteLayerCmux?
    /// The one read in flight; a change meanwhile reads once more after it.
    private var reading: Task<Void, Never>?
    private var readAgain = false
    /// The event stream, while the access allows it.
    private var following: Task<Void, Never>?
    var onChange: (() -> Void)?

    init(window: String?) {
        self.window = window
        fallback = StaticSidebarData(window: window)
        fallback.onChange = { [weak self] in self?.onChange?() }
    }

    deinit {
        reading?.cancel()
        following?.cancel()
    }

    /// Whether the rows are cmux's (false: the made-up ones).
    var isLive: Bool { live != nil }

    var snapshot: SidebarSnapshot { live ?? fallback.snapshot }

    /// Reads from `cmux` from now on, whenever the person's access allows.
    func attach(_ cmux: RemoteLayerCmux) {
        self.cmux = cmux
        accessChanged()
    }

    /// The access the person gave changed: follow cmux, or go back to the made-up rows.
    func accessChanged() {
        following?.cancel()
        following = nil
        refresh()
        guard let cmux, cmux.isAvailable, cmux.access >= .control else { return }
        let events = cmux.events(["workspace"])
        // The surface's one stream; it ends with the access, and the next change of the access opens another.
        following = Task { [weak self] in
            do { for try await _ in events { self?.refresh() } } catch {}
        }
    }

    /// Reads the rows again, off the main thread; the rows shown stay until the answer is here.
    func refresh() {
        guard let cmux, cmux.isAvailable, cmux.access >= .see else {
            reading?.cancel()
            reading = nil
            show(nil)
            return
        }
        guard reading == nil else { return readAgain = true }
        readAgain = false
        reading = Task { [weak self, weak cmux] in
            let reply = try? await cmux?.call("snapshot.get")
            guard !Task.isCancelled, let self else { return }
            self.reading = nil
            if let reply, let rows = SidebarSnapshot.live(reply, window: self.window, chief: Self.chief) { self.show(rows) }
            if self.readAgain { self.refresh() }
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
        // The row shows chosen at once; cmux's answer, read after the action, has the last word.
        next.selected = id
        show(next)
        let workspace = id == next.chief.id ? next.home : id
        let action: CmuxJSON = workspace == nil ? "home.openChief" : "goToWorkspace"
        let args: CmuxJSON = workspace.map { id -> CmuxJSON in ["workspace": .string(id)] } ?? [:]
        // Called from the person's click or key, as a change of what they look at must be.
        Task { [weak self, weak cmux] in
            _ = try? await cmux?.call("action.run", ["action": action, "args": args, "origin": "script", "wait": true])
            self?.refresh()
        }
    }
}
