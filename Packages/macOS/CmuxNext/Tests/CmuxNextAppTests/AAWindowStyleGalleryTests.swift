import AppKit
@testable import CmuxNextDesign
import CmuxNextDesignTokens
@testable import CmuxNextSidebar
@testable import CmuxNextTabs
import CmuxTheme
import Foundation
import CmuxNextDesignTestSupport
import Testing

/// The window style gallery (`appearance.chromeStyle`): the tab shape gallery's window corner (the sidebar list, a
/// pane's tab strip and the frame's chrome, from the app's own views, ``AATabShapeGalleryTests/scene(dark:)``) under
/// every window style, dark and light, at Default and Compact density. Design-propose dp-b00427d1e5 passed Classic on
/// the condition that Classic, Flat and Connected Tab Sheet show side by side and differ in more than tone: Classic's
/// sidebar and tab bar take ``ThemeTokens/chromeStripTone``, a hairline runs under its tabs and its selected tab takes the pane's
/// colour. The sidebar and strip owners paint those surfaces in the app (`SidebarContainerView`, `PaneContentView`);
/// here an underlay paints what those owners read (`Palette.surfaceOverride`). Written under `window-style-gallery/`
/// with `all.png` (rows: dark default, dark compact, light default, light compact; columns: the styles), bundled to
/// `window-style-gallery.tar` for `cmux-ci run --artifact`. The render runs only with `CMUX_TEST_REQUIRE_GUI=1`; the
/// tone check runs always.
@MainActor @Suite(.designSettingsHeld, .serialized, .closesItsWindows) struct AAWindowStyleGalleryTests {
    static let styles: [ChromeStyle] = [.flat, .classic, .connectedTabSheet, .shell]
    static let densities: [(DensityPreset, String)] = [(.cozy, "default"), (.compact, "compact")]

    /// Runs `body` under `style` and `density`, with the style's surface backgrounds on the app scope, then puts them back.
    static func with<T>(_ style: ChromeStyle, _ density: DensityPreset, _ body: () throws -> T) rethrows -> T {
        try AATabShapeGalleryTests.with(.block, .oneColor) {
            let saved = ThemeScope.app.surfaceBackgrounds
            defer { ThemeScope.app.setSurfaceBackgrounds(saved) }
            DesignSettings.shared.chromeStyle = style
            DesignSettings.shared.densityTokens = density.tokens
            ThemeScope.app.setSurfaceBackgrounds(SurfaceBackgrounds(stripTone: style.stripTone))
            return try body()
        }
    }

    /// The scene with the sidebar's and the strip's surfaces under them, the sidebar's edge line, and the tab row's
    /// divider at ``Metrics/tabRowDividerStrength``, as their owners paint them in the window.
    static func scene(dark: Bool) throws -> (AATabShapeGalleryTests.Scene, sidebar: NSColor?, strip: NSColor?) {
        let scene = try AATabShapeGalleryTests.scene(dark: dark)
        let root = scene.root
        let sidebarFill = root.performWithTheme { Palette.surfaceOverride(.sidebar) }
        let stripFill = scene.strip.performWithTheme { Palette.surfaceOverride(.tabBar) }
        let sidebarUnder = CALayer()
        sidebarUnder.frame = CGRect(x: 0, y: 0, width: AATabShapeGalleryTests.sidebarWidth, height: root.bounds.height)
        sidebarUnder.backgroundColor = sidebarFill?.cgColor
        root.layer?.insertSublayer(sidebarUnder, at: 0)
        if Metrics.sidebarBorderWidth > 0 {
            let edge = CALayer()
            edge.frame = CGRect(x: AATabShapeGalleryTests.sidebarWidth - Metrics.sidebarBorderWidth, y: 0,
                                width: Metrics.sidebarBorderWidth, height: root.bounds.height)
            edge.backgroundColor = root.performWithTheme { Palette.chromeDivider }.cgColor
            root.layer?.addSublayer(edge)
        }
        if let host = scene.strip.superview {
            let stripUnder = CALayer()
            stripUnder.frame = scene.strip.frame
            stripUnder.backgroundColor = stripFill?.cgColor
            host.layer?.insertSublayer(stripUnder, at: 0)
            let strength = Metrics.tabRowDividerStrength
            if strength > 0 {
                let line = CALayer()
                let weight = Metrics.lineWidth(Metrics.dividerThickness)
                line.frame = CGRect(x: scene.strip.frame.minX, y: scene.strip.frame.minY - weight, width: scene.strip.frame.width, height: weight)
                let ink = scene.strip.performWithTheme { Palette.chromeDivider }
                line.backgroundColor = ink.withAlphaComponent(ink.alphaComponent * strength).cgColor
                host.layer?.addSublayer(line)
            }
        }
        scene.strip.cells.values.forEach { $0.updateColors(animated: false) }
        scene.settle()
        return (scene, sidebarFill, stripFill)
    }

    /// Only Classic tones its sidebar and tab bar, a step darker than the window in both appearances.
    @Test(arguments: [true, false])
    func onlyClassicTonesTheSidebarAndTabBar(dark: Bool) throws {
        for style in Self.styles {
            try Self.with(style, .cozy) {
                let (scene, sidebar, strip) = try Self.scene(dark: dark)
                defer { scene.window.close() }
                if style == .classic {
                    #expect(sidebar != nil && strip != nil, "Classic paints no chrome tone (\(dark ? "dark" : "light"))")
                    #expect(Metrics.tabRowDividerStrength == 1)
                } else {
                    #expect(sidebar == nil && strip == nil, "\(style) paints a chrome tone")
                }
            }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_TEST_REQUIRE_GUI"] == "1"))
    func renderGallery() throws {
        let packageRoot = AANestedGroupsGalleryTests.packageRoot
        let out = packageRoot.appending(path: "window-style-gallery")
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var images: [CGImage] = []
        for dark in [true, false] {
            for (density, densityName) in Self.densities {
                for style in Self.styles {
                    let image = try Self.with(style, density) {
                        let (scene, _, _) = try Self.scene(dark: dark)
                        defer { scene.window.close() }
                        return try scene.image()
                    }
                    images.append(image)
                    try AAGroupHeaderDensityGalleryTests.write(
                        image, to: out.appending(path: "\(style.rawValue)-\(densityName)-\(dark ? "dark" : "light").png"))
                }
            }
        }
        let columns = Self.styles.count
        let w = images[0].width, h = images[0].height, gap = 16, rows = images.count / columns
        let ctx = try #require(CGContext(data: nil, width: columns * w + (columns - 1) * gap, height: rows * h + (rows - 1) * gap,
                                         bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(gray: 0.5, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
        for (i, image) in images.enumerated() {
            let col = i % columns, row = i / columns
            ctx.draw(image, in: CGRect(x: col * (w + gap), y: (rows - 1 - row) * (h + gap), width: w, height: h))
        }
        try AAGroupHeaderDensityGalleryTests.write(try #require(ctx.makeImage()), to: out.appending(path: "all.png"))

        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        tar.currentDirectoryURL = packageRoot
        tar.arguments = ["cf", "window-style-gallery.tar", "window-style-gallery"]
        try tar.run()
        tar.waitUntilExit()
        #expect(tar.terminationStatus == 0)
    }
}
