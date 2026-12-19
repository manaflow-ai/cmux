import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
@testable import CmuxNextTabs
import CmuxNextTestSupport
import CmuxTheme
import Foundation
import QuartzCore
import Testing

/// Colored groups with colored members (Lawrence 2026-12-05: "i want to see how it looks if we have a
/// tab/screen/workspace group and then have colored tabs/workspaces/screens inside of it"). Three surfaces, each drawn
/// by its real view: workspace groups in the sidebar (`SidebarListView`), tab groups in the tab bar (`TabStripView`;
/// the screen bar draws its screen groups with the same view, `ScreenBarMapping`) and tab groups in the vertical tab
/// list (`VerticalTabListView`). Each holds the same three groups:
/// - a blue group with plain members,
/// - a group with no color and red and green members,
/// - a purple group with orange, cyan and purple members.
/// A shot per selected member (one in each group, so each case shows selected and unselected), dark and light.
/// Written under `color-nesting-gallery/` as `<surface>-<appearance>-<n>.png` plus one `<surface>.png` grid each
/// (columns dark then light, a row per selection), bundled to `color-nesting-gallery.tar` for the GUI lane's artifacts.
@MainActor @Suite(.serialized, .closesItsWindows) struct AAColorNestingGalleryTests {
    /// The selected member's id in each shot: one in the blue group, one in the group with no color, one in the purple group.
    static let selections = ["plain-2", "none-1", "mixed-2"]

    // MARK: Workspace groups (sidebar)

    static func sections() -> [SidebarSection] {
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        func ws(_ id: String, _ title: String, _ color: GroupColor? = nil) -> SidebarWorkspace {
            SidebarWorkspace(id: WorkspaceID(id), title: title, color: color)
        }
        return [SidebarSection(kind: .machine(machine), nodes: [
            .workspace(ws("loose", "workspace-392")),
            .group(SidebarGroup(id: GroupID("g-plain"), name: "Blue group", color: .blue, workspaces: [
                ws("plain-1", "Plain member"), ws("plain-2", "Plain member"),
            ])),
            .group(SidebarGroup(id: GroupID("g-none"), name: "No color", custom: GroupTint.noneWire, workspaces: [
                ws("none-1", "Red member", .red), ws("none-2", "Green member", .green),
            ])),
            .group(SidebarGroup(id: GroupID("g-mixed"), name: "Purple group", color: .purple, workspaces: [
                ws("mixed-1", "Orange member", .orange), ws("mixed-2", "Cyan member", .cyan), ws("mixed-3", "Purple member", .purple),
            ])),
            .workspace(ws("loose-2", "Loose, colored", .yellow)),
        ])]
    }

    static func sidebar(selected: String) -> NSView {
        TunableStore.shared.register(SidebarTunables.all)
        let model = SidebarModel(sections: sections(), activeWorkspaceID: WorkspaceID(selected))
        let list = SidebarListView(model: model)
        list.frame = NSRect(x: 0, y: 0, width: 270, height: 420)
        list.reload(animated: false)
        return list
    }

    // MARK: Tab groups (tab bar, screen bar, vertical tab list)

    static func tabModel(selected: String) -> TabStripModel {
        let plain = TabGroupID("plain"), none = TabGroupID("none"), mixed = TabGroupID("mixed")
        func tab(_ id: String, _ title: String, _ group: TabGroupID?, _ color: GroupColor? = nil) -> TabItem {
            TabItem(id: TabID(id), title: title, groupID: group, tint: color)
        }
        return TabStripModel(tabs: [tab("loose", "Inbox", nil),
                                    tab("plain-1", "Plain", plain), tab("plain-2", "Plain", plain),
                                    tab("none-1", "Red", none, .red), tab("none-2", "Green", none, .green),
                                    tab("mixed-1", "Orange", mixed, .orange), tab("mixed-2", "Cyan", mixed, .cyan),
                                    tab("mixed-3", "Purple", mixed, .purple),
                                    tab("loose-2", "Yellow", nil, .yellow)],
                             groups: [TabGroupItem(id: plain, name: "Blue", colorToken: .blue),
                                      TabGroupItem(id: none, name: "No color", tint: .none),
                                      TabGroupItem(id: mixed, name: "Purple", colorToken: .purple)],
                             selectedID: TabID(selected))
    }

    static func strip(selected: String) -> NSView {
        TunableStore.shared.register(TabTunables.all)
        let strip = TabStripView(model: tabModel(selected: selected))
        strip.frame = NSRect(x: 0, y: 0, width: 1100, height: 44)
        return strip
    }

    static func vertical(selected: String) -> NSView {
        TunableStore.shared.register(TabTunables.all)
        let list = VerticalTabListView(model: tabModel(selected: selected))
        list.frame = NSRect(x: 0, y: 0, width: VerticalTabListView.expandedWidth, height: 420)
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
        let out = root.appending(path: "color-nesting-gallery")
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let surfaces: [(String, () -> NSColor, (String) -> NSView)] = [
            ("workspace-groups", { Palette.sidebarBackground }, { Self.sidebar(selected: $0) }),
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
        tar.arguments = ["cf", "color-nesting-gallery.tar", "color-nesting-gallery"]
        try tar.run()
        tar.waitUntilExit()
        #expect(tar.terminationStatus == 0)
    }
}
