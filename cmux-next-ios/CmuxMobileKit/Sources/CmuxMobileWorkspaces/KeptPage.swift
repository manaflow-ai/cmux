#if os(iOS)
import Foundation

/// The last workspaces' pages kept warm between pushes (the shell's Workspaces stack): a push of a
/// workspace shown a moment ago takes the source it was left with, and with it the tabs' views and
/// chat transcripts that source built, instead of building them again inside the push's first frame
/// (140 to 220 ms on an iPhone 17 Pro simulator, the chat bench's `open` pass). The push itself is
/// still the system's, so its Back, its back swipe and the bar's morph from the list's items into
/// the page's stay UIKit's own.
///
/// Kept: the page up and the one left before it, newest last. A page is built again, as a push did,
/// when code shows its workspace anew (`generation`, the shell's `workspacePage`), when its workspace
/// closed (it is not reused), and when the team changes (`removeAll`).
@MainActor
public final class KeptPages<Page: AnyObject> {
    public static var limit: Int { 2 }

    private struct Entry {
        let id: String
        let generation: Int
        let page: Page
    }

    private var entries: [Entry] = []

    public init() {}

    /// The workspaces kept, oldest first.
    public var ids: [String] { entries.map(\.id) }

    /// `id`'s page for `generation`: the kept one when it was built for that generation and is still
    /// `reusable`, else a new one from `make`. Either way it is the newest; the oldest past the limit
    /// is let go.
    public func page(_ id: String, generation: Int, reusable: (Page) -> Bool = { _ in true },
                     make: () -> Page) -> (page: Page, reused: Bool) {
        if let index = entries.firstIndex(where: { $0.id == id }) {
            let entry = entries.remove(at: index)
            if entry.generation == generation, reusable(entry.page) {
                entries.append(entry)
                return (entry.page, true)
            }
        }
        let page = make()
        entries.append(Entry(id: id, generation: generation, page: page))
        if entries.count > Self.limit { entries.removeFirst(entries.count - Self.limit) }
        return (page, false)
    }

    /// Lets every page go but `id`'s (another team's workspaces left the list).
    public func keepOnly(_ id: String?) {
        entries.removeAll { $0.id != id }
    }
}

/// The Workspaces stack's kept sources (``KeptPages``), read by a pushed `WorkspaceScreen`.
public typealias KeptSources = KeptPages<WorkspaceTabsSource>

extension WorkspaceTabsSource {
    /// A kept source serves the next push of its workspace only while the workspace is listed and
    /// did not close under the person (+ClosedUnderYou): a closed page is built again, as before.
    var reusableWhenKept: Bool {
        workspace != nil && !store.heldClosedRows.contains(store.resolvedWorkspaceID(workspaceID))
    }
}
#endif
