#if os(iOS)
import CmuxMobileSupport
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
/// (`OverviewMenu.showsKitRows`). With the host's `model` (`TabsDataSource.overviewMenuModel()`),
/// the rows are made from it alone, and change only when it does.
struct OverviewHostMenu<Source: TabsDataSource>: View {
    let source: Source
    var model: TabsKitMenuModel? = nil
    let actions: MenuActions<OverviewMenuAction>

    var body: some View {
        #if DEBUG
        let _ = MenuBuildProbe.built("tabs.grid.more.rows")
        #endif
        let sections = OverviewMenu.sections(model.map(source.overviewMenu) ?? source.overviewMenu())
        if OverviewMenu.showsKitRows(sections) {
            Button(OverviewMenu.closeAllTitle, systemImage: OverviewMenu.closeAllSymbol, role: .destructive) { actions(.closeAll) }
        } else {
            TabsKitMenuRows(sections)
        }
    }
}

/// What the grid's menus ask of it (`TabOverview.menuActions`).
enum OverviewMenuAction {
    case newTab(TabsKitNewTabOption)
    /// (+) with no option: the source says why.
    case newTabUnavailable
    /// Select Tabs' Close, Pin and Copy Links, on these tabs; each ends Select Tabs.
    case close([String])
    case pin([String])
    case copy([URL])
    case closeAll
}

/// The grid's (+): one kind makes it at once; several make it a menu ("New", with a hint naming
/// them). Its own view of plain values and the grid's kept actions: the grid runs again with every
/// change of its tabs (a title, a page's progress, an agent at work), and the menu built inline was
/// built again with it, open or not, so its rows re-laid out under the finger (`MenuSnapshot`).
struct OverviewNewTabMenu: View, Equatable {
    let options: [TabsKitNewTabOption]
    let side: CGFloat
    let actions: MenuActions<OverviewMenuAction>

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.options == b.options && a.side == b.side && a.actions === b.actions
    }

    var body: some View {
        Group {
            if options.count > 1 {
                Menu {
                    #if DEBUG
                    let _ = MenuBuildProbe.built("tabs.grid.new")
                    #endif
                    ForEach(options) { option in
                        Button(option.title, systemImage: option.systemImage) { actions(.newTab(option)) }
                    }
                } label: {
                    plusGlyph
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
            } else {
                // With no option, (+) stays and a tap says why (`TabsDataSource.newTabUnavailable`).
                Button { actions(options.first.map { .newTab($0) } ?? .newTabUnavailable) } label: { plusGlyph }
                    .buttonStyle(.plain)
            }
        }
        .accessibilityLabel(options.count > 1 ? "New" : "New Tab")
        .accessibilityHint(options.count > 1 ? "Shows " + options.map(\.title).joined(separator: " and ") : "")
    }

    private var plusGlyph: some View {
        Image(systemName: "plus").font(.system(size: 22, weight: .regular))
            // The system's label color (the theme's `label` pair is the same black and white): no
            // read of the environment's theme, which is a new value on each write around the grid
            // (its colors are new `UIColor` providers) and ran this menu again with every one.
            .foregroundStyle(.primary)
            .frame(width: side, height: side).contentShape(.circle)
    }
}

/// Select Tabs' Close: its own view of plain values, as `OverviewNewTabMenu`.
struct OverviewSelectCloseMenu: View, Equatable {
    let closeTitle: String
    let keys: [String]
    let side: CGFloat
    let actions: MenuActions<OverviewMenuAction>

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.closeTitle == b.closeTitle && a.keys == b.keys && a.side == b.side && a.actions === b.actions
    }

    var body: some View {
        Menu {
            #if DEBUG
            let _ = MenuBuildProbe.built("tabs.select.close")
            #endif
            Button(closeTitle, role: .destructive) { actions(.close(keys)) }
        } label: {
            Text("Close").font(.system(size: 17)).padding(.horizontal, 12).frame(height: side).contentShape(.rect)
        }
        .disabled(keys.isEmpty)
    }
}

/// Select Tabs' More (Pin, Copy Links): its own view of plain values, as `OverviewNewTabMenu`.
/// A nil title leaves its row out.
struct OverviewSelectMoreMenu: View, Equatable {
    let pinTitle: String?
    let copyTitle: String?
    let keys: [String]
    let links: [URL]
    let side: CGFloat
    let glyph: CGFloat
    let actions: MenuActions<OverviewMenuAction>

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.pinTitle == b.pinTitle && a.copyTitle == b.copyTitle && a.keys == b.keys && a.links == b.links
            && a.side == b.side && a.glyph == b.glyph && a.actions === b.actions
    }

    var body: some View {
        Menu {
            #if DEBUG
            let _ = MenuBuildProbe.built("tabs.select.more")
            #endif
            if let pinTitle {
                Button(pinTitle, systemImage: "pin") { actions(.pin(keys)) }
            }
            if let copyTitle {
                Button(copyTitle, systemImage: "link") { actions(.copy(links)) }
            }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: glyph, weight: .medium))
                .frame(width: side, height: side).contentShape(.rect)
        }
        .disabled(keys.isEmpty)
        .accessibilityLabel("More")
    }
}

/// The kit's own grid More (no host bar to draw it): its own view, equal for the same source, so
/// the grid's runs leave it; its rows still follow what `overviewMenu()` reads (`OverviewHostMenu`).
struct OverviewMoreMenu<Source: TabsDataSource>: View, Equatable {
    let source: Source
    let side: CGFloat
    let glyph: CGFloat
    let actions: MenuActions<OverviewMenuAction>
    /// `source`'s identity, compared off the main actor.
    private let sourceID: ObjectIdentifier

    init(source: Source, side: CGFloat, glyph: CGFloat, actions: MenuActions<OverviewMenuAction>) {
        self.source = source
        self.side = side
        self.glyph = glyph
        self.actions = actions
        sourceID = ObjectIdentifier(source)
    }

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.sourceID == b.sourceID && a.side == b.side && a.glyph == b.glyph && a.actions === b.actions
    }

    var body: some View {
        // What the rows list, from a snapshot (`MenuSnapshotHost`): a workspace's rows read the
        // workspace, which every Mac publish changes (agents at work), and rows read live were
        // built again with each one, open or not.
        let source = source
        MenuSnapshotHost(read: { source.overviewMenuModel() }) { model, _ in
            Menu {
                #if DEBUG
                let _ = MenuBuildProbe.built("tabs.grid.more")
                #endif
                // The host's menu when it makes one (a workspace's: New Tab, Select Tabs, its own
                // actions, Close All Tabs), else the kit's Close All Tabs.
                OverviewHostMenu(source: source, model: model, actions: actions)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: glyph, weight: .medium))
                    .foregroundStyle(.primary)
                    .frame(width: side, height: side)
                    .contentShape(.circle)
            }
        }
    }
}
#endif
