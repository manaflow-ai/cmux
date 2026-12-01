import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Foundation
import Testing

/// "Agents on this site" (RFD 0125 D9) on the current Page Info main page, its three looks
/// (``PageInfoAgentStyle``: `rows`, `captionDefault`, `compact`) plus `none` (no live lease: the page as
/// it was), light and dark. Written as PNGs under `page-info-agent-rows-gallery/` and bundled to
/// `page-info-agent-rows-gallery.tar` for `cmux-ci run --artifact`. Runs only with `CMUX_TEST_REQUIRE_GUI=1`.
@MainActor @Suite(.serialized, .closesItsWindows) struct AAPageInfoAgentRowsGalleryTests {
    static func render(_ style: PageInfoAgentStyle?, dark: Bool) throws -> CGImage {
        _ = NSApplication.shared
        let model = PageInfoModel()
        model.site = PageInfoSite(url: URL(string: "https://github.com/manaflow-ai"), kind: .web(.secure))
        model.permissions = [SitePermissionState(kind: .camera, setting: .ask, isDefault: true)]
        model.agents = style == nil ? nil : PageInfoAgentRowsTests.twoLeases
        model.agentStyle = style ?? .rows
        let page = PageInfoPages(model: model, send: { _ in }).build()
        let width = PageInfoStyle.bubbleWidth
        page.frame = NSRect(x: 0, y: 0, width: width, height: 10)
        page.layoutSubtreeIfNeeded()
        let height = max(80, page.fittingSize.height)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: width, height: height), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        defer { window.closeAfterTest() }
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let root = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        root.wantsLayer = true
        root.appearance = window.appearance
        root.layer?.backgroundColor = (dark ? NSColor(white: 0.16, alpha: 1) : NSColor(white: 0.97, alpha: 1)).cgColor
        window.contentView = root
        page.frame = root.bounds
        page.autoresizingMask = [.width, .height]
        root.addSubview(page)
        window.orderFrontRegardless()
        root.layoutSubtreeIfNeeded()
        CATransaction.flush()
        root.display()
        let rep = try #require(root.bitmapImageRepForCachingDisplay(in: root.bounds))
        root.cacheDisplay(in: root.bounds, to: rep)
        return try #require(rep.cgImage)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_TEST_REQUIRE_GUI"] == "1"))
    func renderGallery() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let out = root.appending(path: "page-info-agent-rows-gallery")
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let looks: [(String, PageInfoAgentStyle?)] = [("none", nil)] + PageInfoAgentStyle.allCases.map { ($0.rawValue, $0) }
        for (name, style) in looks {
            for (mode, dark) in [("light", false), ("dark", true)] {
                let image = try Self.render(style, dark: dark)
                let url = out.appending(path: "\(name)-\(mode).png")
                let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
                CGImageDestinationAddImage(dest, image, nil)
                #expect(CGImageDestinationFinalize(dest))
            }
        }
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.currentDirectoryURL = root
        tar.arguments = ["cf", "page-info-agent-rows-gallery.tar", "page-info-agent-rows-gallery"]
        try tar.run()
        tar.waitUntilExit()
        #expect(tar.terminationStatus == 0)
    }
}
