import AppKit
@testable import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing

/// Leo 2026-12-10: "one little bug with teh swift icons on the top right. the ellipsis is not themed. this seems like a
/// common occurnece, so let's see where other oddieis occur". Then: "But why did 79033 have some things unthemed?".
/// A bare `NSPopUpButton` and `NSSearchField` (before) beside `ThemedPopUpButton` and a search `ThemedFieldBox` (after),
/// as Batch Rename, First Run Import, Screenshots, Files and the Find section draw them now, in a dark, a light and a
/// tinted custom theme. Written under `themed-controls-gallery/` as `<theme>-<before|after>.png` and `gallery.png` (themes top to
/// bottom, before left and after right), bundled to `themed-controls-gallery.tar` for `cmux-ci run --artifact`.
@MainActor @Suite(.serialized, .closesItsWindows) struct AAThemedControlsGalleryTests {
    static let packageRoot = AANestedGroupsGalleryTests.packageRoot
    static let themes: [(name: String, file: String, dark: Bool)] = [
        ("soft-blue-dark", "Soft Blue", true), ("soft-blue-light", "Soft Blue Light", false), ("dracula", "Dracula", true),
    ]

    static func render(theme: String, dark: Bool, before: Bool) throws -> CGImage {
        _ = NSApplication.shared
        let margin: CGFloat = 16
        let size = NSSize(width: 260, height: 32 + 8 + 28 + margin * 2)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: 100, y: 100), size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let root = NSView(frame: NSRect(origin: .zero, size: size))
        root.wantsLayer = true
        root.appearance = window.appearance
        window.contentView = root
        let input = try AANestedGroupsGalleryTests.input(theme)
        _ = ThemeScope.app.store.apply(input)
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec(theme), input: input, animated: false)
        scope.root(root)
        root.layer?.backgroundColor = scope.perform { Palette.windowBackground.withAlphaComponent(1) }.cgColor
        let popup: NSPopUpButton = before ? NSPopUpButton(frame: .zero, pullsDown: false) // themed-control-allow: the gallery's before
            : ThemedPopUpButton(frame: .zero, pullsDown: false)
        popup.addItems(withTitles: ["Find and Replace", "Add Text", "Format"])
        popup.sizeToFit()
        popup.setFrameOrigin(NSPoint(x: margin, y: size.height - margin - popup.frame.height))
        root.addSubview(popup)
        let searchFrame = NSRect(x: margin, y: margin, width: size.width - margin * 2, height: 28)
        if before {
            let search = NSSearchField(frame: searchFrame) // themed-control-allow: the gallery's before
            search.stringValue = "notes"
            root.addSubview(search)
        } else {
            let field = ThemedTextField()
            field.stringValue = "notes"
            let box = ThemedFieldBox(field: field, height: 28, search: true)
            box.translatesAutoresizingMaskIntoConstraints = true
            box.frame = searchFrame
            root.addSubview(box)
        }
        window.orderFrontRegardless()
        root.layoutSubtreeIfNeeded()
        for view in AANestedGroupsGalleryTests.all(root) { view.needsDisplay = true; view.needsLayout = true; view.displayIfNeeded() }
        CATransaction.flush()
        let rep = try #require(root.bitmapImageRepForCachingDisplay(in: root.bounds))
        root.cacheDisplay(in: root.bounds, to: rep)
        let image = try #require(rep.cgImage)
        window.close()
        return image
    }

    /// Runs only with `CMUX_TEST_REQUIRE_GUI` set (the fleet's opt-in for drawing tests): it writes files.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_TEST_REQUIRE_GUI"] == "1"))
    func renderGallery() throws {
        let out = Self.packageRoot.appending(path: "themed-controls-gallery")
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var rows: [[CGImage]] = []
        for theme in Self.themes {
            var row: [CGImage] = []
            for before in [true, false] {
                let image = try Self.render(theme: theme.file, dark: theme.dark, before: before)
                try AAGroupHeaderDensityGalleryTests.write(image, to: out.appending(path: "\(theme.name)-\(before ? "before" : "after").png"))
                row.append(image)
            }
            rows.append(row)
        }
        try AAGroupHeaderDensityGalleryTests.write(try AAFaviconStyleGalleryTests.sheet(rows), to: out.appending(path: "gallery.png"))
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.currentDirectoryURL = Self.packageRoot
        tar.arguments = ["cf", "themed-controls-gallery.tar", "themed-controls-gallery"]
        try tar.run()
        tar.waitUntilExit()
        #expect(tar.terminationStatus == 0)
    }
}
