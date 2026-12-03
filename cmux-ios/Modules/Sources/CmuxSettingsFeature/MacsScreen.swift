import CmuxDesignSystem
import CmuxDomain
import CmuxPagedList
import SwiftUI

/// Settings → Devices: the account's Macs with this iPhone's link to each. A Mac that is no
/// longer used can be removed (a trailing swipe or a long press, then a confirmation).
///
/// Also pushed from the Workspaces tab when no Mac is connected.
public struct MacsScreen: View {
    let macs: any MacDirectory
    @State private var pendingRemoval: Mac?
    /// Macs whose removal is in flight (shown dimmed, not removable twice).
    @State private var removing: Set<Mac.ID> = []
    @State private var failure: UserFacingError?

    public init(macs: any MacDirectory) {
        self.macs = macs
    }

    public var body: some View {
        let tags = MacNameTags(macs.macs)
        PagedList(
            direction: .down,
            sections: MacsRows.sections(macs: macs.macs, phase: macs.phase, tags: tags, removing: removing),
            phase: .loaded,
            edge: .end,
            loadMore: {},
            retry: { await macs.refresh() }
        ) { row in
            MacsRowView(row: row) { pendingRemoval = $0 }
        }
        .pagedAppearance(.insetGrouped, minRowHeight: Sizing.settingsRow)
        .pagedSwipeActions { row in
            guard case let .mac(value) = row, !value.isRemoving else { return [] }
            return [
                PagedListAction("Remove", systemImage: "trash", tint: Palette.danger.color) { pendingRemoval = value.mac },
            ]
        }
        .pagedRefresh { await macs.refresh() }
        .pagedIdentifier("settings.devices.list")
        .background(Palette.bgGrouped.color.ignoresSafeArea())
        .navigationTitle("Devices")
        .navigationBarTitleDisplayMode(.inline)
        .settingsControlTint()
        .task { await macs.refresh() }
        // A centered alert, not a dialog on the row: with same-name Macs a popover could point at
        // the other Mac. The title names the Mac with its tag.
        .alert(
            pendingRemoval.map { "Remove \(tags.displayName($0))?" } ?? "",
            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
            presenting: pendingRemoval
        ) { mac in
            Button("Cancel", role: .cancel) {}
            Button("Remove", role: .destructive) { remove(mac) }
        } message: { mac in
            Text(verbatim: MacRemovalCopy.explanation(mac, displayName: tags.displayName(mac)))
        }
        .alert(
            failure?.title ?? "",
            isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } }),
            presenting: failure
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { failure in
            if let message = failure.message { Text(verbatim: message) }
        }
    }

    private func remove(_ mac: Mac) {
        guard !removing.contains(mac.id) else { return }
        removing.insert(mac.id)
        Task {
            defer { removing.remove(mac.id) }
            do throws(UserFacingError) {
                try await macs.remove(mac.id)
                Haptics.success()
            } catch {
                failure = error
                Haptics.error()
            }
        }
    }
}

/// One row of the Devices page. A row that holds no Mac (the loading line, the empty line, a
/// failed load) is a row like the others, so the list can draw every state of the page.
enum MacsRow: Identifiable, Equatable, Sendable {
    case mac(MacRowValue)
    /// One quiet line where the Macs would be: still loading, or none yet.
    case note(String)
    /// The Macs could not be read.
    case failure(String)

    var id: String {
        switch self {
        case let .mac(value): "mac:\(value.mac.id)"
        case .note: "note"
        case .failure: "failure"
        }
    }
}

/// Everything a Mac's row draws from.
struct MacRowValue: Equatable, Sendable {
    var mac: Mac
    /// The tag that tells same-name Macs apart; nil for a unique name.
    var tag: String?
    var isRemoving: Bool
}

/// The Devices page as sections of rows, for each state of the directory.
enum MacsRows {
    static let loading = "Loading…"
    static let empty = "No Macs yet. Open cmux on your Mac and sign in with this account."
    static let footer = "Removed Macs can return when you sign in again."

    static func sections(macs: [Mac], phase: LoadPhase, tags: MacNameTags, removing: Set<Mac.ID>) -> [PagedListSection<MacsRow>] {
        var rows = macs.map { MacsRow.mac(MacRowValue(mac: $0, tag: tags.tag(for: $0.id), isRemoving: removing.contains($0.id))) }
        var sections: [PagedListSection<MacsRow>] = []
        var failure: MacsRow?
        if case let .failed(error) = phase { failure = .failure(words(for: error)) }
        if rows.isEmpty {
            switch phase {
            case .loading: rows = [.note(loading)]
            case .loaded: rows = [.note(empty)]
            // Nothing to show but why: the failure takes the Macs' place.
            case .failed: rows = failure.map { [$0] } ?? []
            }
            failure = nil
        }
        sections.append(PagedListSection("macs", items: rows, header: "Macs", footer: footer))
        // Macs read earlier stay; the failure goes under them.
        if let failure { sections.append(PagedListSection("failure", items: [failure])) }
        return sections
    }

    /// A failure as one line: what happened, then what to do.
    static func words(for error: UserFacingError) -> String {
        guard let message = error.message, !message.isEmpty else { return error.title }
        let title = error.title
        let ends = title.last.map { ".!?…".contains($0) } ?? true
        return "\(title)\(ends ? "" : ".") \(message)"
    }
}

/// Draws one row of the Devices page.
struct MacsRowView: View {
    let row: MacsRow
    let requestRemoval: @MainActor (Mac) -> Void

    var body: some View {
        switch row {
        case let .mac(value):
            MacRow(value: value, requestRemoval: requestRemoval)
        case let .note(text):
            Text(verbatim: text)
                .font(Typeface.meta)
                .foregroundStyle(Palette.label2)
                .settingsTextColumn()
                .frame(maxWidth: .infinity, alignment: .leading)
        case let .failure(text):
            Text(verbatim: text)
                .font(Typeface.meta)
                .foregroundStyle(Palette.danger)
                .settingsTextColumn()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
