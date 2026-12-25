import CmuxRemoteSession
import Foundation

/// Pane text find-window read in an earlier opening, kept while the pane is unchanged.
///
/// Each entry holds the ``RemoteTmuxPaneActivity`` taken before its text was read. A
/// later opening uses the text only when the pane's activity is the same again, so a
/// pane that printed anything, scrolled, or was resized or cleared is read afresh.
@MainActor
final class RemoteTmuxFindWindowTextCache {
    private struct Entry {
        let activity: RemoteTmuxPaneActivity
        let text: RemoteTmuxPaneText
        let bytes: Int
    }

    /// The text every opening of find-window in the app reads from and adds to.
    static let shared = RemoteTmuxFindWindowTextCache()

    /// The most text kept across every pane.
    let maximumBytes: Int
    private var entries: [RemoteTmuxFindWindowCandidate.ID: Entry] = [:]
    private(set) var bytes = 0

    init(maximumBytes: Int = RemoteTmuxFindWindowModel.maximumTextBytes) {
        self.maximumBytes = maximumBytes
    }

    /// The text read for `id` when its activity was `activity`; nil when the pane has
    /// changed since or was never kept.
    func text(for id: RemoteTmuxFindWindowCandidate.ID, activity: RemoteTmuxPaneActivity) -> RemoteTmuxPaneText? {
        guard let entry = entries[id], entry.activity == activity else { return nil }
        return entry.text
    }

    /// Keeps `text`, read after `activity` was taken, unless it would go past ``maximumBytes``.
    func store(_ text: RemoteTmuxPaneText, for id: RemoteTmuxFindWindowCandidate.ID, activity: RemoteTmuxPaneActivity) {
        remove(id)
        let size = Self.byteCount(of: text)
        guard bytes + size <= maximumBytes else { return }
        entries[id] = Entry(activity: activity, text: text, bytes: size)
        bytes += size
    }

    /// Drops every pane not in `ids`, such as panes that closed or hosts that went away.
    func keepOnly(_ ids: Set<RemoteTmuxFindWindowCandidate.ID>) {
        for id in entries.keys where !ids.contains(id) { remove(id) }
    }

    /// Drops `id`'s text.
    func remove(_ id: RemoteTmuxFindWindowCandidate.ID) {
        if let old = entries.removeValue(forKey: id) { bytes -= old.bytes }
    }

    static func byteCount(of text: RemoteTmuxPaneText) -> Int {
        text.lines.reduce(0) { $0 + $1.utf8.count }
    }
}
