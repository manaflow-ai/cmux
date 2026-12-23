import Foundation

/// What an agent in a workspace is doing, as a sidebar row marks it.
enum SidebarStatus: String, CaseIterable, Sendable {
    case working
    case needsYou
    case done
    case idle

    /// The word shown beside the title in a wide sidebar, and read by accessibility.
    var word: String {
        switch self {
        case .working: "working"
        case .needsYou: "needs you"
        case .done: "done"
        case .idle: "idle"
        }
    }
}

/// One row: Chief, or a workspace.
struct SidebarEntry: Equatable, Sendable {
    var id: String
    var title: String
    var status: SidebarStatus
    var unread: Int

    /// What accessibility reads for the row: its title, its status when it has one to tell, and its unread count.
    var accessibilityLabel: String {
        var parts = [title]
        if status != .idle { parts.append(status.word) }
        if unread > 0 { parts.append("\(unread) unread") }
        return parts.joined(separator: ", ")
    }
}

/// Everything the sidebar draws, at one moment.
struct SidebarSnapshot: Equatable, Sendable {
    var chief: SidebarEntry
    var workspaces: [SidebarEntry]
    /// The id of the selected row (Chief's or a workspace's), if any.
    var selected: String?
    /// The workspace the Chief row shows (cmux's home workspace), when the window lists one.
    var home: String?

    /// The rows top to bottom: Chief, then the workspaces.
    var entries: [SidebarEntry] { [chief] + workspaces }

    var selectedIndex: Int? {
        selected.flatMap { id in entries.firstIndex { $0.id == id } }
    }

    /// The row an arrow key moves to from row `index` (nil: no row yet), `delta` rows down. It stops at both ends;
    /// with no row yet, down starts at the top and up at the bottom.
    func index(from index: Int?, by delta: Int) -> Int {
        let last = workspaces.count
        guard let index else { return delta >= 0 ? 0 : last }
        return min(max(index + delta, 0), last)
    }
}

/// THE SEAM between the sidebar sample's view and cmux's state. The view reads ``snapshot`` on the main thread (it
/// must never wait: cmux shows its own sidebar while a helper has no first picture, or leaves input unanswered for 3
/// seconds), asks for a row with ``select(_:)``, and redraws when ``onChange`` runs.
@MainActor
protocol SidebarDataSource: AnyObject {
    /// Chief and the workspaces of this surface's window, as last known. Always answers at once.
    var snapshot: SidebarSnapshot { get }
    /// Runs on the main thread after ``snapshot`` changed.
    var onChange: (() -> Void)? { get set }
    /// The person chose the row with this id (a click, Return, or its menu's Open).
    func select(_ id: String)
}

/// Made-up rows, the same in every window, so the sample draws its first frame with no work and no access. They are
/// what the sample shows until the person gave it access to cmux (``CmuxSidebarData``, SidebarLiveData.swift).
@MainActor
final class StaticSidebarData: SidebarDataSource {
    /// The cmux window the surface draws for (`--cmux-window`); the live source lists that window's workspaces.
    let window: String?
    private(set) var snapshot: SidebarSnapshot
    var onChange: (() -> Void)?

    init(window: String?) {
        self.window = window
        let rows: [(String, SidebarStatus, Int)] = [
            ("Website redesign", .working, 0),
            ("Billing API", .needsYou, 3),
            ("Release notes for the spring update, second draft", .done, 1),
            ("Search indexing", .working, 0),
            ("Onboarding flow", .idle, 0),
            ("Mobile sign-in", .needsYou, 12),
            ("Data export", .done, 0),
            ("Flaky test hunt", .working, 128),
            ("Docs cleanup", .idle, 0),
            ("Performance pass", .working, 0),
            ("Settings page", .idle, 2),
            ("Importer", .done, 0),
            ("Accessibility audit", .needsYou, 1),
            ("Dependency updates", .idle, 0),
            ("Design tokens", .working, 0),
            ("Crash reports", .done, 4),
            ("Localization", .idle, 0),
            ("Keyboard shortcuts", .idle, 0),
        ]
        let workspaces = rows.enumerated().map { index, row in
            SidebarEntry(id: "workspace-\(index + 1)", title: row.0, status: row.1, unread: row.2)
        }
        snapshot = SidebarSnapshot(chief: SidebarEntry(id: "chief", title: "Chief", status: .working, unread: 2),
                                   workspaces: workspaces, selected: workspaces.first?.id)
    }

    /// Selects the row and reads it (its unread count goes to zero), as cmux's own sidebar does. An id no row has
    /// changes nothing.
    func select(_ id: String) {
        var next = snapshot
        if next.chief.id == id {
            next.chief.unread = 0
        } else if let index = next.workspaces.firstIndex(where: { $0.id == id }) {
            next.workspaces[index].unread = 0
        } else {
            return
        }
        next.selected = id
        guard next != snapshot else { return }
        snapshot = next
        onChange?()
    }
}
