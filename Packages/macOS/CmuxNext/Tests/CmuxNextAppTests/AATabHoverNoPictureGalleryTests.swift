import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Foundation
import Testing

/// The tab hover card of a tab with no picture known (Leo 2026-11-22: "if the previews dont show up, what's the
/// point?"): the card before (an empty frame with the tab's glyph), the compact card for each kind of tab (browser
/// loading, hibernated, terminal, agent chat, Markdown page) and a tab whose picture was kept, dark and light, from
/// `TabHoverCardGallery.noPictureCards`. `CMUX_TEST_REQUIRE_GUI=1`; writes `tab-hover-no-picture-gallery.tar` (one PNG
/// per card and appearance, and `all.png`) for `cmux-ci run --artifact`.
@MainActor @Suite(.serialized, .closesItsWindows) struct AATabHoverNoPictureGalleryTests {
    static let canvas = AAWorkspaceHoverCardVariantsGalleryTests.canvas  // its label band is placed on this size

    /// One card on a plain window background, as AppKit draws it.
    static func render(_ host: NSView, dark: Bool) throws -> CGImage {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: 100, y: 100), size: canvas), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.closeAfterTest() }
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let root = NSView(frame: NSRect(origin: .zero, size: canvas))
        let fill = dark ? NSColor(srgbRed: 0.12, green: 0.13, blue: 0.17, alpha: 1) : NSColor(srgbRed: 0.97, green: 0.97, blue: 0.98, alpha: 1)
        root.wantsLayer = true
        root.appearance = window.appearance
        root.layer?.backgroundColor = fill.cgColor
        window.contentView = root
        host.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            host.topAnchor.constraint(equalTo: root.topAnchor, constant: 40),
        ])
        window.orderFrontRegardless()
        root.layoutSubtreeIfNeeded()
        for view in AANestedGroupsGalleryTests.all(root) {
            view.layoutSubtreeIfNeeded()
            view.layer?.removeAllAnimations()
            view.needsDisplay = true
            view.displayIfNeeded()
        }
        CATransaction.flush()
        // The card alone, laid on the background drawn straight into the still (a cached display of the root
        // draws the glass's backdrop blank).
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let shot = try #require(rep.cgImage)
        let scale = CGFloat(shot.width) / max(host.bounds.width, 1)
        let ctx = try #require(CGContext(data: nil, width: Int(canvas.width * scale), height: Int(canvas.height * scale), bitsPerComponent: 8,
                                         bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(fill.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
        let frame = host.frame
        let y = root.isFlipped ? canvas.height - frame.maxY : frame.minY
        ctx.draw(shot, in: CGRect(x: frame.minX * scale, y: y * scale, width: CGFloat(shot.width), height: CGFloat(shot.height)))
        return try #require(ctx.makeImage())
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_TEST_REQUIRE_GUI"] == "1"))
    func renderGallery() throws {
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }
        let root = AANestedGroupsGalleryTests.packageRoot
        let out = root.appending(path: "tab-hover-no-picture-gallery")
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var shots: [Bool: [CGImage]] = [true: [], false: []]
        var names: [String] = []
        for dark in [true, false] {
            let cards = TabHoverCardGallery.noPictureCards(picture: AATabHoverCardSweepGalleryTests.page(seed: 3))
            #expect(cards.count >= 5, "fewer than three no-picture variants")
            for (index, card) in cards.enumerated() {
                let image = try AAWorkspaceHoverCardVariantsGalleryTests.labeled(try Self.render(card.view, dark: dark), card.name, dark: dark)
                shots[dark]?.append(image)
                let slug = card.name.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }
                try AAGroupHeaderDensityGalleryTests.write(image, to: out.appending(path: String(format: "%02d-", index) + String(slug) + (dark ? "-dark" : "-light") + ".png"))
                if dark { names.append(card.name) }
            }
        }
        try AAGroupHeaderDensityGalleryTests.write(try AAWorkspaceHoverCardVariantsGalleryTests.sheet(shots[true] ?? [], shots[false] ?? [], columns: 4),
                                                   to: out.appending(path: "all.png"))
        print("tab-hover-no-picture-gallery\n" + names.joined(separator: "\n"))
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.currentDirectoryURL = root
        tar.arguments = ["cf", "tab-hover-no-picture-gallery.tar", "tab-hover-no-picture-gallery"]
        try tar.run()
        tar.waitUntilExit()
        #expect(tar.terminationStatus == 0)
    }
}
