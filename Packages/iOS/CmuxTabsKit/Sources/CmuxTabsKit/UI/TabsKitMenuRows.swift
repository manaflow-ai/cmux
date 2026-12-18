#if os(iOS)
import SwiftUI

/// Sections of `TabsKitMenuItem` as the rows of a system menu (the content of a SwiftUI `Menu`):
/// a section per group, under its title when it has one, a destructive row in the system's red, a
/// row with `children` as a submenu. A row whose `accessibilityLabel` is set is read by it, and
/// one with an `image` shows it in place of its symbol.
///
/// The grid's More shows the host's sections in place of its own row (`TabsDataSource.overviewMenu()`);
/// a host that draws that menu itself (a host bar's item) puts the same rows in its own `Menu`.
public struct TabsKitMenuRows: View {
    private let sections: [TabsKitMenuSection]

    public init(_ sections: [TabsKitMenuSection]) {
        self.sections = OverviewMenu.sections(sections)
    }

    /// Groups with no header (a submenu's).
    public init(_ groups: [[TabsKitMenuItem]]) {
        self.init(groups.map { TabsKitMenuSection($0) })
    }

    public var body: some View {
        // visible-only: a system menu's few sections, built when it opens; the menu lays them out itself.
        ForEach(Array(sections.enumerated()), id: \.offset) { _, section in
            if let title = section.title, !title.isEmpty {
                Section(title) { rows(section.items) }
            } else {
                Section { rows(section.items) }
            }
        }
    }

    @ViewBuilder
    private func rows(_ items: [TabsKitMenuItem]) -> some View {
        ForEach(items) { item in
            if item.children.isEmpty {
                Button(role: item.isDestructive ? .destructive : nil) { item.action() } label: { label(item) }
                    .disabled(!item.isEnabled)
                    .accessibilityLabel(item.accessibilityLabel ?? item.title)
                    .accessibilityIdentifier("tabs.menu.\(item.id)")
            } else {
                Menu {
                    TabsKitMenuRows(item.children)
                } label: {
                    label(item)
                }
                .disabled(!item.isEnabled)
                .accessibilityLabel(item.accessibilityLabel ?? item.title)
                .accessibilityIdentifier("tabs.menu.\(item.id)")
            }
        }
    }

    /// The title's own label as well: a system menu makes its row from the text.
    private func label(_ item: TabsKitMenuItem) -> some View {
        Label { Text(item.title).accessibilityLabel(item.accessibilityLabel ?? item.title) } icon: { item.image ?? Image(systemName: item.systemImage) }
    }
}

/// The grid's More, read from the source in a view of its own: the grid's body (which runs on
/// every change of the grid) only names this view, and the source is asked when the menu's rows
/// are made or what they read changes. The host's menu when it makes one, else the kit's own row
/// (`OverviewMenu.showsKitRows`).
struct OverviewHostMenu<Source: TabsDataSource>: View {
    let source: Source
    let onCloseAll: () -> Void

    var body: some View {
        let sections = OverviewMenu.sections(source.overviewMenu())
        if OverviewMenu.showsKitRows(sections) {
            Button(OverviewMenu.closeAllTitle, systemImage: OverviewMenu.closeAllSymbol, role: .destructive, action: onCloseAll)
        } else {
            TabsKitMenuRows(sections)
        }
    }
}
#endif
