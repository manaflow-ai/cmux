import AppKit
import CmuxNextActions
@testable import CmuxNextApp
@testable import CmuxNextDesign
import CmuxNextSidebarActions
import CmuxNextTestSupport
import Foundation
import Testing

/// Stills of the workspace menu's identity header with its Description field (classic's row menu edited a
/// workspace's description), light and dark: a described workspace, an undescribed one (the placeholder),
/// and the header as before, with no description action. Written under `ws-description-gallery/` in the
/// package and bundled to `ws-description-gallery.tar` for `cmux-ci run --artifact`.
@MainActor @Suite(.serialized, .closesItsWindows) struct AAWorkspaceDescriptionGalleryTests {
    private static func header(description: String?, describes: Bool, dark: Bool) throws -> CGImage {
        let registry = ActionRegistry.standard()
        let target = ActionTargetRef(kind: .workspace, id: "ws")
        for id: ActionID in ["renameWorkspace", "palette.workspaceColor", "palette.resetWorkspaceColor"] { registry.bind(id, invoke: { _ in }) }
        if describes {
            for id: ActionID in ["editWorkspaceDescription", "palette.clearWorkspaceDescription"] { registry.bind(id, invoke: { _ in }) }
        }
        let menu = registry.makeContextMenu(for: .workspaceRow, target: target)
        MenuIdentityHeader.install(in: menu, registry: registry, target: target, name: "Every subagent in a VM", rename: "renameWorkspace",
                                   description: description, describe: describes ? "editWorkspaceDescription" : nil,
                                   clearDescription: "palette.clearWorkspaceDescription")
        let view = try #require(menu.items.first?.view as? MenuIdentityHeaderView)
        menu.removeItem(at: 0)
        let width = max(view.frame.width, 300), height = view.frame.height + 16
        return try AAWorkspaceNoColorGalleryTests.draw(width: width, height: height, dark: dark) { root, scope in
            view.adoptMenuScope(scope)
            view.frame = NSRect(x: 0, y: 8, width: width, height: view.frame.height)
            root.addSubview(view)
        }
    }

    /// Runs only with `CMUX_TEST_REQUIRE_GUI` set (the fleet's opt-in for drawing tests): it writes files.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_TEST_REQUIRE_GUI"] == "1"))
    func renderGallery() throws {
        let root = AANestedGroupsGalleryTests.packageRoot
        let out = root.appending(path: "ws-description-gallery")
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for (mode, dark) in [("light", false), ("dark", true)] {
            let stills: [(String, CGImage)] = [
                ("menu-header-described", try Self.header(description: "Ship the beta to testers", describes: true, dark: dark)),
                ("menu-header-undescribed", try Self.header(description: nil, describes: true, dark: dark)),
                ("menu-header-before", try Self.header(description: nil, describes: false, dark: dark)),
            ]
            for (name, image) in stills {
                let url = out.appending(path: "\(name)-\(mode).png")
                let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
                CGImageDestinationAddImage(dest, image, nil)
                #expect(CGImageDestinationFinalize(dest))
            }
        }
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.currentDirectoryURL = root
        tar.arguments = ["cf", "ws-description-gallery.tar", "ws-description-gallery"]
        try tar.run()
        tar.waitUntilExit()
        #expect(tar.terminationStatus == 0)
    }
}
