import AppKit
import CmuxAgentBrands
import CmuxNextDesign
import Foundation
import ImageIO
import Testing

/// Computer Use and Browser Use icon directions (Lawrence 2026-12-05 on the agent menu's two blue tiles: "come up with
/// better icons for these and show me"): ``ToolMarkGallerySheet`` light and dark, the shipped tiles first, written under
/// `tool-marks-gallery/` and bundled to `tool-marks-gallery.tar`. Screens only; it asserts no taste.
/// `CMUX_TEST_REQUIRE_GUI=1`.
@MainActor @Suite(.serialized) struct AAToolMarksGalleryTests {
    static func tile(_ name: String) throws -> CGImage {
        let url = AANestedGroupsGalleryTests.repoRoot.appending(path: "webviews/src/agent-session/acpmux/icons/\(name).png")
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    /// Each tool draws its mark from the agent brand catalog, the one source the harness marks come from: a gap here
    /// is a row with no icon (Lawrence 2026-12-05).
    @Test func everyToolHasACatalogMark() throws {
        for tool in ToolMark.allCases {
            let spec = try #require(AgentBrandCatalog.spec(for: tool.brand), "\(tool.rawValue) has no mark in design/agent-icons")
            #expect(!spec.overlays.isEmpty, "\(tool.rawValue) lost its gradient")
            let image = try #require(AgentBrandRenderer.image(spec, pixelSize: 28, style: .brand, dark: false))
            #expect(image.width == 28)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_TEST_REQUIRE_GUI"] == "1"))
    func renderGallery() throws {
        let packageRoot = AANestedGroupsGalleryTests.packageRoot
        let out = packageRoot.appending(path: "tool-marks-gallery")
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let current: [ToolMark: CGImage] = [.computerUse: try Self.tile("computerUseTile"), .browserUse: try Self.tile("browserUseTile")]
        for dark in [false, true] {
            let image = try #require(ToolMarkGallerySheet(dark: dark, current: current).image())
            try AAGroupHeaderDensityGalleryTests.write(image, to: out.appending(path: "tool-marks-\(dark ? "dark" : "light").png"))
        }
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.currentDirectoryURL = packageRoot
        tar.arguments = ["cf", "tool-marks-gallery.tar", "tool-marks-gallery"]
        try tar.run()
        tar.waitUntilExit()
        #expect(tar.terminationStatus == 0)
    }
}
