import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
@testable import CmuxNextTabs
import CmuxNextTestSupport
import CmuxTheme
import Foundation
import QuartzCore
import Testing

/// Pinned and unpinned colored workspaces, tabs and screens side by side (Lawrence 2026-12-06: "workspaces/tab color
/// needs to apply to pinned workspaces/screens/tabs properly"), each drawn by its real view: the sidebar's Pinned block
/// over the workspace list (`SidebarListView`), the tab bar (`TabStripView`; the screen bar draws its screens with the
/// same view, `ScreenBarMapping`) and the vertical tab list (`VerticalTabListView`). Every surface holds the same colors
/// pinned and not: red (a swatch), green (a color and no icon) and purple (a symbol), and an uncolored one.
/// A shot per selection (a pinned one, an unpinned one), dark and light, under `pinned-color-gallery/` as
/// `<surface>-<appearance>-<n>.png` plus one `<surface>.png` grid each (columns dark then light, a row per selection),
/// bundled to `pinned-color-gallery.tar` for the GUI lane's artifacts.
@MainActor @Suite(.serialized, .closesItsWindows) struct AAPinnedColorGalleryTests {
    /// The selected workspace or tab in each shot: a pinned one, then an unpinned one.
    static let selections = ["pin-green", "list-green"]

    static let colored: [(id: String, title: String, icon: WorkspaceIcon?, color: GroupColor?)] = [
        ("red", "Red swatch", .swatch(.red), .red), ("green", "Green, no icon", nil, .green),
        ("purple", "Purple symbol", .symbol("star", tint: .purple), .purple), ("plain", "No color", nil, nil),
    ]

    // MARK: Sidebar: Pinned over the list

    static func sidebar(selected: String) -> NSView {
        TunableStore.shared.register(SidebarTunables.all)
        let items = colored.map { LayoutItem(id: LayoutItemID("itm_pin-\($0.id)"), ref: .workspace("local:pin-\($0.id)")) }
        let pinned = SidebarLayoutDocument.pinnedSection(items: items)
        let rows = colored.map { SidebarWorkspace(id: WorkspaceID("list-\($0.id)"), title: $0.title, icon: $0.icon, color: $0.color) }
        let model = SidebarModel(sections: [
            SidebarSection(kind: .custom(SidebarCustomSection(id: pinned.id.rawValue)), nodes: []),
            SidebarSection(kind: .machine(SidebarMachine(id: .local, name: "This Mac", kind: .local)), nodes: rows.map { .workspace($0) }),
        ], activeWorkspaceID: WorkspaceID(selected))
        var infos: [LayoutItemID: SidebarItemInfo] = [:]
        for (item, entry) in zip(items, colored) {
            let row = SidebarWorkspace(id: WorkspaceID("pin-\(entry.id)"), title: entry.title, icon: entry.icon, color: entry.color)
            var info = SidebarItemInfo(workspaceRow: row, color: entry.color)
            (info.workspace, info.workspaceRow, info.isActive) = (row.id, row, "pin-\(entry.id)" == selected)
            infos[item.id] = info
        }
        model.itemInfo = infos
        let list = SidebarListView(model: model)
        var metrics = SidebarRegionMetrics.standard
        metrics.trailingTrim = SidebarStyle.rowTrailingTrim
        list.blocks = SidebarListBlocks(sections: [pinned.id.rawValue: pinned], infos: model.resolvedItemInfo, collapsed: [],
                                        look: .quiet, metrics: metrics, drawsLines: false, appHeights: [:])
        list.frame = NSRect(x: 0, y: 0, width: 270, height: 380)
        list.reload(animated: false)
        // The band marks its shown item as the app does (`SidebarView+Sections` sets it from the selection).
        if let item = items.first(where: { $0.ref == .workspace("local:\(selected)") }) { list.activeTopItem = item.id }
        return list
    }

    // MARK: Tabs (the tab bar, the screen bar, the vertical tab list)

    static func tabModel(selected: String) -> TabStripModel {
        var tabs: [TabItem] = []
        for pinned in [true, false] {
            for entry in colored {
                let id = "\(pinned ? "pin" : "list")-\(entry.id)"
                tabs.append(TabItem(id: TabID(id), title: entry.title, icon: entry.id == "green" ? .none : .symbol("terminal"),
                                    isPinned: pinned, tint: entry.color))
            }
        }
        return TabStripModel(tabs: tabs, selectedID: TabID(selected))
    }

    static func strip(selected: String) -> NSView {
        TunableStore.shared.register(TabTunables.all)
        let strip = TabStripView(model: tabModel(selected: selected))
        strip.frame = NSRect(x: 0, y: 0, width: 900, height: 44)
        return strip
    }

    static func vertical(selected: String) -> NSView {
        TunableStore.shared.register(TabTunables.all)
        let list = VerticalTabListView(model: tabModel(selected: selected))
        list.frame = NSRect(x: 0, y: 0, width: VerticalTabListView.expandedWidth, height: 300)
        return list
    }

    // MARK: Drawing

    /// Draws `make`'s view in a borderless window in the gallery theme, dark or light.
    static func render(dark: Bool, background: @escaping () -> NSColor, _ make: () -> NSView) throws -> CGImage {
        _ = NSApplication.shared
        TunableStore.shared.activate(file: nil)
        let view = make()
        let size = view.frame.size
        let window = NSWindow(contentRect: NSRect(origin: CGPoint(x: 100, y: 100), size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let root = NSView(frame: NSRect(origin: .zero, size: size))
        root.wantsLayer = true
        root.appearance = window.appearance
        window.contentView = root
        let theme = dark ? "Soft Blue" : "Soft Blue Light"
        let input = try AANestedGroupsGalleryTests.input(theme)
        _ = ThemeScope.app.store.apply(input)
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec(theme), input: input, animated: false)
        scope.root(root)
        root.layer?.backgroundColor = scope.perform { background().withAlphaComponent(1) }.cgColor
        view.frame = root.bounds
        view.autoresizingMask = [.width, .height]
        root.addSubview(view)
        window.orderFrontRegardless()
        (view as? VerticalTabListView)?.relayout()
        for _ in 0..<3 {
            for each in AANestedGroupsGalleryTests.all(root) { each.needsLayout = true }
            root.layoutSubtreeIfNeeded()
        }
        for each in AANestedGroupsGalleryTests.all(root) {
            each.layer?.removeAllAnimations()
            each.needsDisplay = true
            each.displayIfNeeded()
        }
        CATransaction.flush()
        let rep = try #require(root.bitmapImageRepForCachingDisplay(in: root.bounds))
        root.cacheDisplay(in: root.bounds, to: rep)
        return try #require(rep.cgImage)
    }

    /// Columns dark then light, a row per selection, 16 px gaps on a mid gray.
    static func grid(_ dark: [CGImage], _ light: [CGImage]) throws -> CGImage {
        let w = dark[0].width, h = dark[0].height, gap = 16, rows = dark.count
        let ctx = try #require(CGContext(data: nil, width: 2 * w + gap, height: rows * h + (rows - 1) * gap, bitsPerComponent: 8,
                                         bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(gray: 0.5, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
        for row in 0..<rows {
            let y = (rows - 1 - row) * (h + gap)
            ctx.draw(dark[row], in: CGRect(x: 0, y: y, width: w, height: h))
            ctx.draw(light[row], in: CGRect(x: w + gap, y: y, width: w, height: h))
        }
        return try #require(ctx.makeImage())
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_TEST_REQUIRE_GUI"] == "1"))
    func renderGallery() throws {
        let root = AANestedGroupsGalleryTests.packageRoot
        let out = root.appending(path: "pinned-color-gallery")
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let surfaces: [(String, () -> NSColor, (String) -> NSView)] = [
            ("sidebar", { Palette.sidebarBackground }, { Self.sidebar(selected: $0) }),
            ("tab-bar", { Palette.surfaceBackground }, { Self.strip(selected: $0) }),
            ("vertical-tabs", { Palette.windowBackground }, { Self.vertical(selected: $0) }),
        ]
        for (name, background, make) in surfaces {
            var shots: [Bool: [CGImage]] = [:]
            for dark in [true, false] {
                for (index, selected) in Self.selections.enumerated() {
                    let image = try Self.render(dark: dark, background: background) { make(selected) }
                    shots[dark, default: []].append(image)
                    try AAGroupHeaderDensityGalleryTests.write(image, to: out.appending(
                        path: "\(name)-\(dark ? "dark" : "light")-\(index + 1).png"))
                }
            }
            try AAGroupHeaderDensityGalleryTests.write(try Self.grid(shots[true] ?? [], shots[false] ?? []),
                                                       to: out.appending(path: "\(name).png"))
        }
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.currentDirectoryURL = root
        tar.arguments = ["cf", "pinned-color-gallery.tar", "pinned-color-gallery"]
        try tar.run()
        tar.waitUntilExit()
        #expect(tar.terminationStatus == 0)
    }
}
