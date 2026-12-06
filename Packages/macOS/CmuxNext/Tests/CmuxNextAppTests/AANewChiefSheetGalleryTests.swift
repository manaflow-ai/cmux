import AppKit
import CmuxHomeCore
@testable import CmuxNextDesign
@testable import CmuxNextHome
import CmuxNextTestSupport
import CmuxTheme
import Foundation
import Testing

/// Stills of the New Chief sheet, dark and light, sized as ``HomeSheetPresenter`` sizes it (its fitting size),
/// with every place choice wired (the app's own New Chief) and with none (a host without them). The user,
/// 2026-12-04: "empty top gap, crude checkboxes, cramped buttons". `CMUX_TEST_REQUIRE_GUI=1`; writes
/// `new-chief-sheet-gallery.tar` (PNGs and each arranged view's frame) for `cmux-ci run --artifact`.
@MainActor @Suite(.serialized, .closesItsWindows) struct AANewChiefSheetGalleryTests {
    static func render(dark: Bool, wired: Bool, log: inout String) throws -> CGImage {
        _ = NSApplication.shared
        let sheet = HomeNewChiefSheet()
        if wired {
            sheet.onCreateOnMachine = { _, _ in .offline }
            sheet.onCreateOnThisMac = { _, _ in .offline }
        }
        let content = sheet.view
        let theme = dark ? "Soft Blue" : "Soft Blue Light"
        let input = try AANestedGroupsGalleryTests.input(theme)
        _ = ThemeScope.app.store.apply(input)
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec(theme), input: input, animated: false)
        scope.fullStrength.root(content)
        // What HomeSheetPresenter does before it hands the view to the overlay host.
        content.layoutSubtreeIfNeeded()
        content.setFrameSize(content.fittingSize)
        let margin: CGFloat = 32
        let size = NSSize(width: content.frame.width + 2 * margin, height: content.frame.height + 2 * margin)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: 100, y: 100), size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let root = NSView(frame: NSRect(origin: .zero, size: size))
        root.wantsLayer = true
        root.appearance = window.appearance
        window.contentView = root
        scope.root(root)
        root.layer?.backgroundColor = (dark ? NSColor(white: 0.16, alpha: 1) : NSColor(white: 0.93, alpha: 1)).cgColor
        content.setFrameOrigin(NSPoint(x: margin, y: margin))
        root.addSubview(content)
        window.orderFrontRegardless()
        root.layoutSubtreeIfNeeded()
        log += "\(dark ? "dark" : "light") wired=\(wired) sheet=\(content.frame)\n"
        for view in sheet.stack.arrangedSubviews where !view.isHidden {
            log += "  \(type(of: view)) \(view.frame) \((view as? NSControl)?.stringValue.prefix(30) ?? "")\n"
        }
        for view in AANestedGroupsGalleryTests.all(root) {
            view.layoutSubtreeIfNeeded()
            view.layer?.removeAllAnimations()
            view.needsDisplay = true
            view.displayIfNeeded()
        }
        CATransaction.flush()
        let rep = try #require(root.bitmapImageRepForCachingDisplay(in: root.bounds))
        root.cacheDisplay(in: root.bounds, to: rep)
        let image = try #require(rep.cgImage)
        window.closeAfterTest()
        return image
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_TEST_REQUIRE_GUI"] == "1"))
    func renderGallery() throws {
        let root = AANestedGroupsGalleryTests.packageRoot
        let out = root.appending(path: "new-chief-sheet-gallery")
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var log = ""
        for dark in [true, false] {
            for wired in [true, false] {
                let image = try Self.render(dark: dark, wired: wired, log: &log)
                try AAGroupHeaderDensityGalleryTests.write(image, to: out.appending(path: "\(dark ? "dark" : "light")-\(wired ? "wired" : "plain").png"))
            }
        }
        try log.write(to: out.appending(path: "frames.txt"), atomically: true, encoding: .utf8)
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.currentDirectoryURL = root
        tar.arguments = ["cf", "new-chief-sheet-gallery.tar", "new-chief-sheet-gallery"]
        try tar.run()
        tar.waitUntilExit()
        #expect(tar.terminationStatus == 0)
    }
}
