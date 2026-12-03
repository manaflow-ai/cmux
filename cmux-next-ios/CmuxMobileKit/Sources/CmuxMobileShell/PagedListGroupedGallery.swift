#if DEBUG && os(iOS)
import CmuxMobileDesign
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// One Settings page (Devices: Macs with a Scan QR row, Phones, a destructive button, headers and
/// footers) drawn as a grouped ``PagedList`` (`grouped:paged`) and as a SwiftUI `Form`
/// (`grouped:form`), so screenshots side by side, light and dark, show the grouped look matches the
/// system's (verify/paged-list.md, "Sections"). The same row views draw both.
struct PagedListGroupedGallery: View {
    let form: Bool

    enum Row: Identifiable, Equatable {
        case device(id: String, name: String, detail: String, online: Bool)
        case scan
        case remove

        var id: String {
            switch self {
            case .device(let id, _, _, _): id
            case .scan: "scan"
            case .remove: "remove"
            }
        }
    }

    static let macs: [Row] = [
        .device(id: "mac-1", name: "Studio", detail: "Online · cmux 0.62", online: true),
        .device(id: "mac-2", name: "MacBook Pro", detail: "Last seen 2 hours ago", online: false),
        .device(id: "mac-3", name: "Mac mini (build)", detail: "Online · cmux 0.61", online: true),
    ]
    static let phones: [Row] = [
        .device(id: "phone-1", name: "iPhone 17 Pro", detail: "This iPhone", online: true),
        .device(id: "phone-2", name: "iPhone 16 Plus", detail: "Last seen yesterday", online: false),
    ]
    static let macsFooter = "Removed Macs can return when you sign in again."
    static let phonesFooter = "Remove this iPhone with the button below."
    static let removeFooter = "Removal resets Mac approval; signing out keeps it."

    var body: some View {
        NavigationStack {
            Group {
                if form { formPage } else { pagedPage }
            }
            .background(theme.colors.bgGrouped.color.ignoresSafeArea())
            .navigationTitle("Devices")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var formPage: some View {
        Form {
            Section {
                ForEach(Self.macs) { row in
                    Self.draw(row).swipeActions { Button("Remove", role: .destructive) {} }
                }
                Self.draw(.scan)
            } header: { Text("Macs") } footer: { Text(Self.macsFooter) }
            Section {
                ForEach(Self.phones) { row in
                    Self.draw(row).swipeActions { Button("Remove", role: .destructive) {} }
                }
            } header: { Text("Phones") } footer: { Text(Self.phonesFooter) }
            Section {
                Self.draw(.remove)
            } footer: { Text(Self.removeFooter) }
        }
        .scrollContentBackground(.hidden)
        .accessibilityIdentifier("grouped.form")
    }

    private var pagedPage: some View {
        PagedList(direction: .down, sections: [
            PagedListSection("macs", items: Self.macs + [.scan], header: "Macs", footer: Self.macsFooter),
            PagedListSection("phones", items: Self.phones, header: "Phones", footer: Self.phonesFooter),
            PagedListSection("remove", items: [.remove], footer: Self.removeFooter),
        ], phase: .loaded, edge: .end, loadMore: {}, retry: {}) { row in
            Self.draw(row)
        }
        .pagedAppearance(.insetGrouped)
        .pagedSwipeActions(allowsFullSwipe: false) { row in
            guard case .device = row else { return [] }
            return [PagedListAction("Remove", systemImage: "trash", tint: .red, removesRow: true) {}]
        }
        .pagedOnSelect(selectable: { $0 != .remove }) { _ in }
        .pagedIdentifier("grouped.list")
    }

    @ViewBuilder static func draw(_ row: Row) -> some View {
        switch row {
        case .device(let id, let name, let detail, let online):
            HStack(spacing: 12) {
                Image(systemName: id.hasPrefix("mac") ? "desktopcomputer" : "iphone")
                    .foregroundStyle(theme.colors.label2.color)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(theme.type.rowTitle)
                    Text(detail).font(theme.type.meta).foregroundStyle(theme.colors.label2.color)
                }
                Spacer()
                Circle().fill(online ? Color.green : Color.secondary.opacity(0.4)).frame(width: 8, height: 8)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("grouped.row.\(id)")
        case .scan:
            HStack(spacing: 12) {
                Image(systemName: "qrcode.viewfinder").foregroundStyle(Color.accentColor).frame(width: 24)
                Text("Scan QR on your Mac").font(theme.type.rowTitle).foregroundStyle(Color.accentColor)
            }
            // One element, as the Mac rows: an identifier on the bare HStack went to both the image and the text,
            // and a query for it found two (the gallery's grouped shots failed on "Multiple matching elements").
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("grouped.row.scan")
        case .remove:
            Text("Remove This iPhone from My Macs")
                .foregroundStyle(theme.colors.danger.color)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("grouped.row.remove")
        }
    }
}
#endif
