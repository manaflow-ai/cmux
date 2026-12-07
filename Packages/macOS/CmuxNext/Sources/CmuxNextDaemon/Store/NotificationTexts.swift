import CmuxNextCompat
import Foundation

/// The text of each tab's unread notification, which its workspace's hover card shows (and its sidebar row, with
/// `sidebar.workspaceRow.notification` on): each live notification's text by id, and the ledger's newest unread
/// text by surface, seeded at connect.
///
/// Each is observed one key at a time (`ObservedMap`): a sidebar row reads its own tab's text, so a notification
/// posted to another workspace maps no other row again (TYPING UNDER LOAD F6: every row with an unread tab
/// re-mapped on every `notify`).
///
/// The maps are private and written in two places only (``setLedger(_:on:in:)``, ``set(_:of:on:in:)``): each
/// compares first, and a text that changed names the workspaces that hold a tab on its surface
/// (`WorkspaceRowChanges`, through the store's index), so no write of a text can skip its row and a text written
/// again as it was names nothing.
@MainActor
final class NotificationTexts {
    /// How many live notifications keep their text; the oldest go first.
    static let limit = 512

    private let live = ObservedMap<NotificationID, String>()
    private let ledgerTexts = ObservedMap<SurfaceID, String>()
    /// The surface of each live notification that has a text: a text dropped past the limit names its surface's
    /// rows with no walk of the tabs. Plain, not observed: only writes read it.
    private var surfaces: [NotificationID: SurfaceID?] = [:]
    /// The surfaces with a ledger text. Plain, not observed (a writer must not read the observed key set).
    private var ledgerSurfaces: Set<SurfaceID> = []

    /// The text of `tab`'s unread notification, nil when it has none. A notification that arrived while connected
    /// is matched by id; one posted before the app connected comes from the ledger.
    func text(for tab: TabModel) -> String? {
        guard let marker = tab.notification, marker.unread else { return nil }
        // Each read observes its one key (`ObservedMap`): a text posted for another tab re-runs nothing that read this one.
        return live[marker.notification] ?? ledgerTexts.value(of: tab.surface)
    }

    /// Seeds the texts of notifications posted before this connection from the `list-notifications` ledger (newest
    /// first): each surface keeps its newest unacknowledged one. Only the surfaces whose text changed notify their
    /// readers and name their workspaces' rows.
    func seed(_ entries: [ListNotificationsRequest.Entry], in store: DaemonStore) {
        var texts: [SurfaceID: String] = [:]
        for entry in entries where !entry.acknowledged {
            guard let surface = entry.surface, texts[surface] == nil,
                  let text = Self.text(title: entry.title, body: entry.body) else { continue }
            texts[surface] = text
        }
        for surface in ledgerSurfaces where texts[surface] == nil { setLedger(nil, on: surface, in: store) }
        for (surface, text) in texts { setLedger(text, on: surface, in: store) }
    }

    /// A notification arrived: it replaces its surface's ledger text, even with a blank one, and keeps its own.
    func record(_ notification: DaemonNotification, in store: DaemonStore) {
        if let surface = notification.surface { setLedger(nil, on: surface, in: store) }
        guard let text = Self.text(title: notification.title, body: notification.body) else { return }
        set(text, of: notification.notification, on: notification.surface, in: store)
        if surfaces.count > Self.limit, let oldest = surfaces.keys.min(by: { $0.rawValue < $1.rawValue }) {
            set(nil, of: oldest, on: nil, in: store)
            // Its id never comes back: drop its slot too, so the map stays at the limit.
            live.compact { $0 != oldest }
        }
    }

    /// The one write of a ledger text: nothing when `surface` already has `text`.
    private func setLedger(_ text: String?, on surface: SurfaceID, in store: DaemonStore) {
        guard (ledgerSurfaces.contains(surface) ? ledgerTexts.value(of: surface) : nil) != text else { return }
        ledgerTexts[surface] = text
        if text == nil { ledgerSurfaces.remove(surface) } else { ledgerSurfaces.insert(surface) }
        store.index.rowChanged(surface: surface, store.rows)
    }

    /// The one write of a live notification's text: nothing when `id` already has `text`. A removal names the
    /// surface the text was kept for.
    private func set(_ text: String?, of id: NotificationID, on surface: SurfaceID?, in store: DaemonStore) {
        guard live.value(of: id) != text else { return }
        let shown = text == nil ? surfaces[id] ?? nil : surface
        live[id] = text
        if text == nil { surfaces.removeValue(forKey: id) } else { surfaces.updateValue(surface, forKey: id) }
        if let shown { store.index.rowChanged(surface: shown, store.rows) }
    }

    /// The body, else the title, trimmed; nil when both are blank.
    static func text(title: String, body: String) -> String? {
        for text in [body, title] {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }
}
