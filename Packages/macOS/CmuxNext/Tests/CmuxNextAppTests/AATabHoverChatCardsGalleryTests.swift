import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import CmuxTheme
import Foundation
import Testing

/// Stills of every tab hover card in `TabHoverCardGallery` (Leo, ask-41ab071a20: "this hover preview is a bit stuff"),
/// the real card on the real hover glass, dark and light: among them the three chat cards (working shows its prompt,
/// idle its last reply, needs input the permission it asks for). Written under `tab-hover-cards/`, bundled to
/// `tab-hover-cards.tar` for `cmux-ci run --artifact`.
@MainActor @Suite(.serialized, .closesItsWindows) struct AATabHoverChatCardsGalleryTests {
    static let canvas = NSSize(width: 360, height: 300)

    static func render(dark: Bool, host: NSView) throws -> CGImage {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: 100, y: 100), size: canvas), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.closeAfterTest() }
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let root = NSView(frame: NSRect(origin: .zero, size: canvas))
        root.wantsLayer = true
        root.appearance = window.appearance
        window.contentView = root
        let theme = dark ? "Soft Blue" : "Soft Blue Light"
        let input = try AANestedGroupsGalleryTests.input(theme)
        _ = ThemeScope.app.store.apply(input)
        let scope = ThemeScope(level: .room)
        scope.setOverride(ThemeSpec(theme), input: input, animated: false)
        scope.root(root)
        host.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            host.topAnchor.constraint(equalTo: root.topAnchor, constant: 20),
        ])
        window.orderFrontRegardless()
        root.layoutSubtreeIfNeeded()
        (host as? ThemeResponsive)?.themeDidChange()
        for view in AANestedGroupsGalleryTests.all(root) {
            view.layoutSubtreeIfNeeded()
            view.layer?.removeAllAnimations()
            view.needsDisplay = true
            view.displayIfNeeded()
        }
        CATransaction.flush()
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let shot = try #require(rep.cgImage)
        let scale = CGFloat(shot.width) / max(host.bounds.width, 1)
        let ctx = try #require(CGContext(data: nil, width: Int(canvas.width * scale), height: Int(canvas.height * scale), bitsPerComponent: 8,
                                         bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        // A fixed window color: a dynamic palette color resolves in the process's (light) appearance inside the image.
        ctx.setFillColor(dark ? CGColor(srgbRed: 0.12, green: 0.13, blue: 0.17, alpha: 1) : CGColor(srgbRed: 0.97, green: 0.97, blue: 0.98, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: CGFloat(ctx.width), height: CGFloat(ctx.height)))
        let frame = host.frame
        let y = root.isFlipped ? canvas.height - frame.maxY : frame.minY
        ctx.draw(shot, in: CGRect(x: frame.minX * scale, y: y * scale, width: CGFloat(shot.width), height: CGFloat(shot.height)))
        return try #require(ctx.makeImage())
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_TEST_REQUIRE_GUI"] == "1"))
    func renderGallery() throws {
        let root = AANestedGroupsGalleryTests.packageRoot
        let out = root.appending(path: "tab-hover-cards")
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for dark in [true, false] {
            let appearance = dark ? "dark" : "light"
            for (name, host) in TabHoverCardGallery.cards() {
                let slug = name.lowercased().replacingOccurrences(of: " ", with: "-")
                try AAGroupHeaderDensityGalleryTests.write(try Self.render(dark: dark, host: host),
                                                           to: out.appending(path: "\(slug)-\(appearance).png"))
            }
        }
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.currentDirectoryURL = root
        tar.arguments = ["cf", "tab-hover-cards.tar", "tab-hover-cards"]
        try tar.run()
        tar.waitUntilExit()
        #expect(tar.terminationStatus == 0)
    }
}
