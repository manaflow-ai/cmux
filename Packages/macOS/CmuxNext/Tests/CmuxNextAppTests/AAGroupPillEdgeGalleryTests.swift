import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import CmuxTheme
import Foundation
import Testing

/// Stills of a group header and its rows' pills (Lawrence 2026-12-06: "76203 is not left aligned with prioirty (group
/// thing) fix and show me screenshots"): the real sidebar list drawn offscreen at 2x with the shipped Soft Blue themes,
/// light and dark. A group with no color ("Priority", a selected and a plain row) and a colored group with its rail
/// ("Cloud chats", a hovered and a plain row), under an ungrouped row. Written as PNGs under
/// `.build/group-pill-edge-gallery/` in the package (git ignores `.build/`) and bundled to
/// `.build/group-pill-edge-gallery.tar` for `--artifact`.
@MainActor @Suite(.serialized, .closesItsWindows) struct AAGroupPillEdgeGalleryTests {
    static let selected = WorkspaceID("ws-76203"), hovered = WorkspaceID("ws-next-landing")

    static func sections() -> [SidebarSection] {
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        var priority = SidebarGroup(id: GroupID("g-priority"), name: "Priority", workspaces: [
            SidebarWorkspace(id: selected, title: "76203: Composer text hidden"),
            SidebarWorkspace(id: WorkspaceID("ws-76192"), title: "76192: Hide Cloud mirror folders"),
        ])
        priority.tint = .none
        let cloud = SidebarGroup(id: GroupID("g-cloud-chats"), name: "Cloud chats", color: .blue, workspaces: [
            SidebarWorkspace(id: hovered, title: "cmux.com/next landing page trim"),
            SidebarWorkspace(id: WorkspaceID("ws-407"), title: "workspace-407"),
        ])
        return [SidebarSection(kind: .machine(machine), nodes: [
            .workspace(SidebarWorkspace(id: WorkspaceID("ws-74712"), title: "74712: Cloud chat follow-ups fail")),
            .group(priority), .group(cloud),
        ])]
    }

    static func render(theme: String, dark: Bool) throws -> CGImage {
        _ = NSApplication.shared
        let width: CGFloat = 300, height: CGFloat = 260
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: width, height: height), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let root = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        root.wantsLayer = true
        root.appearance = window.appearance
        window.contentView = root
        let input = try AANestedGroupsGalleryTests.input(theme)
        _ = ThemeScope.app.store.apply(input)
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec(theme), input: input, animated: false)
        scope.root(root)
        root.layer?.backgroundColor = scope.perform { Palette.windowBackground.withAlphaComponent(1) }.cgColor
        let list = SidebarListView(model: SidebarModel(sections: sections(), activeWorkspaceID: selected))
        list.frame = NSRect(x: 0, y: 0, width: width, height: height)
        root.addSubview(list)
        window.orderFrontRegardless()
        list.reload(animated: false)
        list.frame.origin.y = height - list.frame.height
        list.setHovered(.workspace(hovered))
        root.layoutSubtreeIfNeeded()
        for view in AANestedGroupsGalleryTests.all(root) { view.needsDisplay = true; view.displayIfNeeded() }
        CATransaction.flush()
        // 2x, as on a Retina screen, whatever the host's display.
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width * 2), pixelsHigh: Int(height * 2),
                                                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = root.bounds.size
        root.cacheDisplay(in: root.bounds, to: rep)
        let image = try #require(rep.cgImage)
        window.close()
        return image
    }

    /// Runs only with `CMUX_TEST_REQUIRE_GUI` set (the fleet's opt-in for drawing tests): it writes files.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_TEST_REQUIRE_GUI"] == "1"))
    func renderGallery() throws {
        let build = AANestedGroupsGalleryTests.packageRoot.appending(path: ".build")
        let out = build.appending(path: "group-pill-edge-gallery")
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for (mode, theme, dark) in [("light", "Soft Blue Light", false), ("dark", "Soft Blue", true)] {
            let image = try Self.render(theme: theme, dark: dark)
            let url = out.appending(path: "group-pill-edge-\(mode).png")
            let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(dest, image, nil)
            #expect(CGImageDestinationFinalize(dest))
        }
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.currentDirectoryURL = build
        tar.arguments = ["cf", "group-pill-edge-gallery.tar", "group-pill-edge-gallery"]
        try tar.run()
        tar.waitUntilExit()
        #expect(tar.terminationStatus == 0)
    }
}
