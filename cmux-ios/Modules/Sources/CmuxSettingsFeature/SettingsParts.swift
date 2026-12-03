import CmuxDesignSystem
import SwiftUI

// What Settings adds to the design system's rows: the page chrome, a row that opens a web page,
// and an email's one line. Icons, labels, gutter rows, avatars, switches and the pressed look are
// the design system's.

extension View {
    /// A Settings page: the system's inset grouped list on `bgGrouped`, 52 pt rows, an inline
    /// title, neutral controls with green switches.
    func settingsPage(_ title: String) -> some View {
        listStyle(.insetGrouped)
            .environment(\.defaultMinListRowHeight, Sizing.settingsRow)
            .scrollContentBackground(.hidden)
            .background(Palette.bgGrouped.color.ignoresSafeArea())
            .navigationTitle(Text(verbatim: title))
            .navigationBarTitleDisplayMode(.inline)
            .neutralControlTint()
    }
}

/// A row that opens a web page: the label, then the disclosure chevron.
struct SettingsLinkRow: View {
    let title: String
    let symbol: String
    let url: String
    @Environment(\.openURL) private var openURL

    init(_ title: String, symbol: String, url: String) {
        self.title = title
        self.symbol = symbol
        self.url = url
    }

    var body: some View {
        Button {
            if let url = URL(string: url) { openURL(url) }
        } label: {
            HStack {
                SettingsLabel(title, symbol: symbol)
                Spacer()
                DisclosureChevron()
            }
        }
    }
}

/// An email address on one line: shrinks, then truncates in the middle; never hyphenated.
struct EmailText: View {
    let email: String

    init(_ email: String) {
        self.email = email
    }

    var body: some View {
        Text(verbatim: email)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .truncationMode(.middle)
    }
}
