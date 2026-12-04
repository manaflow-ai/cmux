#if os(iOS) && DEBUG
import CmuxMobileDesign
import CmuxMobileListKit
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Settings › Developer › List Storage (DEBUG and Demo builds): every list store's size against its
/// cap (cmux-next-ios/docs/infinite-lists.md, rule 7). The shared list cache's quotas and its total
/// first, then the saved-chat stores in Application Support. Measured off the main thread when the
/// page opens, and again on pull to refresh.
struct ListStoragePage: View {
    let report: ListStorageReport
    @State private var rows: [ListStorageReport.Row]?

    var body: some View {
        List {
            Section {
                if let rows {
                    let shared = rows.filter { if case .shared = $0.store { true } else { false } }
                    ForEach(shared) { ListStorageRow(row: $0) }
                    ListStorageRow(title: String(localized: "mobile.developer.listStorage.total", defaultValue: "Total", bundle: .module),
                                   bytes: shared.reduce(0) { $0 + $1.bytes }, capBytes: report.cache.totalCapBytes)
                        .accessibilityIdentifier("settings.listStorage.total")
                } else {
                    Text(String(localized: "mobile.developer.listStorage.measuring", defaultValue: "Measuring…", bundle: .module))
                        .foregroundStyle(theme.colors.label3)
                }
            } header: {
                Text(String(localized: "mobile.developer.listStorage.sharedHeader", defaultValue: "Shared list cache", bundle: .module))
            } footer: {
                Text(String(localized: "mobile.developer.listStorage.sharedFooter", defaultValue: "In Caches, so iOS may purge it. The least recently used rows go first; it trims on low disk and memory warnings, and sign-out empties it.", bundle: .module))
            }
            if let rows {
                Section {
                    ForEach(rows.filter { if case .shared = $0.store { false } else { true } }) { ListStorageRow(row: $0) }
                } header: {
                    Text(String(localized: "mobile.developer.listStorage.savedHeader", defaultValue: "Saved chats", bundle: .module))
                } footer: {
                    Text(String(localized: "mobile.developer.listStorage.savedFooter", defaultValue: "In Application Support, each under its own cap; iOS does not purge them. Sign-out empties them.", bundle: .module))
                }
            }
        }
        .settingsPage(LocalizedStringKey(String(localized: "mobile.developer.listStorage.title", defaultValue: "List Storage", bundle: .module)))
        .task { rows = await report.measure() }
        .refreshable { rows = await report.measure() }
    }
}

/// One store: its name, and its size against its cap with a bar.
private struct ListStorageRow: View {
    let title: String
    let bytes: Int
    let capBytes: Int

    init(title: String, bytes: Int, capBytes: Int) {
        self.title = title
        self.bytes = bytes
        self.capBytes = capBytes
    }

    init(row: ListStorageReport.Row) {
        self.init(title: Self.title(row.store), bytes: row.bytes, capBytes: row.capBytes)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(verbatim: title)
                Spacer()
                Text(verbatim: String(format: String(localized: "mobile.developer.listStorage.usage", defaultValue: "%1$@ of %2$@", bundle: .module),
                                      bytes.formatted(.byteCount(style: .file)), capBytes.formatted(.byteCount(style: .file))))
                    .font(theme.type.meta.monospacedDigit())
                    .foregroundStyle(theme.colors.label2)
            }
            ProgressView(value: Double(min(bytes, capBytes)), total: Double(max(1, capBytes)))
                .tint(bytes > capBytes ? .red : theme.colors.label2.color)
        }
        .accessibilityElement(children: .combine)
    }

    static func title(_ store: ListStorageReport.Store) -> String {
        switch store {
        case .shared(.chiefTranscripts): String(localized: "mobile.developer.listStorage.chiefTranscripts", defaultValue: "Chief transcripts", bundle: .module)
        case .shared(.agentTranscripts): String(localized: "mobile.developer.listStorage.agentTranscripts", defaultValue: "Agent transcripts", bundle: .module)
        case .shared(.feed): String(localized: "mobile.developer.listStorage.feed", defaultValue: "Feed", bundle: .module)
        case .shared(.workspaces): String(localized: "mobile.developer.listStorage.workspaces", defaultValue: "Workspaces", bundle: .module)
        case .shared(.windowSpill): String(localized: "mobile.developer.listStorage.windowSpill", defaultValue: "Window spill", bundle: .module)
        case .shared(.other): String(localized: "mobile.developer.listStorage.other", defaultValue: "Other lists", bundle: .module)
        case .chiefHistory: String(localized: "mobile.developer.listStorage.chiefHistory", defaultValue: "Chief history", bundle: .module)
        case .agentTranscripts: String(localized: "mobile.developer.listStorage.agentTranscriptCache", defaultValue: "Agent transcript cache", bundle: .module)
        }
    }
}
#endif
