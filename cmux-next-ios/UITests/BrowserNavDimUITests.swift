import XCTest

/// Aziz, 2026-12-04, his iPhone in dark mode on a doc.rust-lang.org tab: "when navigation buttons are
/// dimmed they are too obscured. use the same dimming strategy as safari so that it's obvious there is
/// no forward or back navigation but also obvious that these controls exist." A side ‹ › cannot go to
/// was tinted with a fixed gray measured over Safari's old opaque bar (#5B5B5D dark, #C5C5C7 light),
/// about as bright as the Liquid Glass under it; it now takes the system's disabled tint on glass.
///
/// The frames' driver, not an assertion suite (compile + real verification, Aziz 2026-12-04): each
/// state of the row's ‹ › (no history, back only, both, forward only) over the placement demo's
/// `nav-white`, `nav-dark` (rustdoc's dark theme, #353535) and `nav-black` pages, light and dark, with
/// the horizontal tabs' bottom row (`BrowserBottomRow`) and, with them off, the kit's Thumb Dock. Each
/// frame is attached (`row-…`, `dock-…`) with each glyph's contrast against the glass under it
/// (`navdim-*.json`, WCAG ratio of the glyph's own pixels to the glass's), for a person to look at.
final class BrowserNavDimUITests: XCTestCase {
    /// (name, pages followed after the first, steps back): ‹ › as none, back, both, forward.
    static let states = [("1-none", 0, 0), ("2-back", 1, 0), ("3-both", 2, 1), ("4-forward", 1, 1)]

    override func setUp() {
        continueAfterFailure = true
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    @MainActor
    func testNavCapsuleLight() {
        frames(.light, horizontalTabs: true)
    }

    @MainActor
    func testNavCapsuleDark() {
        frames(.dark, horizontalTabs: true)
    }

    /// Horizontal tabs off: the kit's Thumb Dock, shown while the page has history.
    @MainActor
    func testThumbDock() {
        frames(.dark, horizontalTabs: false, pages: ["dark", "white"], states: Array(Self.states.dropFirst()))
        frames(.light, horizontalTabs: false, pages: ["white", "black"], states: Array(Self.states.dropFirst()))
    }

    @MainActor
    private func frames(_ appearance: XCUIDevice.Appearance, horizontalTabs: Bool, pages: [String] = ["white", "dark", "black"],
                        states: [(String, Int, Int)] = BrowserNavDimUITests.states) {
        XCUIDevice.shared.appearance = appearance
        let mode = appearance == .dark ? "dark" : "light"
        let prefix = horizontalTabs ? "row" : "dock"
        for page in pages {
            for (state, steps, back) in states {
                let name = "\(mode)-\(page)"
                let app = XCUIApplication()
                app.launchArguments += ["-cmux-mobile-browser-placement", "nav-\(page)", "-cmuxMobile.settings.browserOpenDefault", "phone",
                                        "-cmuxMobile.settings.horizontalTabs", horizontalTabs ? "YES" : "NO",
                                        "-devswitch.shell.toolbarPlacement", "bottom", "-devswitch.browser.keybar", "groups",
                                        "-cmux-mobile-browser-nav-steps", "\(steps)", "-cmux-mobile-browser-nav-back", "\(back)",
                                        // The app's own appearance setting: the simulator does not follow `XCUIDevice.appearance` on macOS 27 hosts.
                                        "-cmuxMobile.settings.appearance", mode]
                app.launchArguments += ZeroArm.arguments
                app.launch()
                capture(app, prefix: prefix, name: name, state: state, back: back < steps, forward: back > 0)
                app.terminate()
            }
        }
        attachRecords("\(prefix)-\(mode)")
    }

    /// Waits for ‹ › to show the state, then captures it and measures each glyph against the glass under it.
    @MainActor
    private func capture(_ app: XCUIApplication, prefix: String, name: String, state: String, back: Bool, forward: Bool) {
        let backButton = app.buttons["Page Back"].firstMatch
        let forwardButton = app.buttons["Page Forward"].firstMatch
        let deadline = Date().addingTimeInterval(25)
        while !(backButton.exists && forwardButton.exists && backButton.isEnabled == back && forwardButton.isEnabled == forward),
              Date() < deadline { pause(0.3) }
        // The page paints and the glass settles.
        pause(1.2)
        let shot = XCUIScreen.main.screenshot()
        attach(shot, "\(prefix)-\(name)-\(state)")
        guard backButton.exists, forwardButton.exists else {
            XCTFail("\(prefix) \(name) \(state): no ‹ ›\n\(app.debugDescription)")
            return
        }
        guard let pixels = Pixels(shot, points: app.frame.size) else { return }
        for (side, button, wanted) in [("back", backButton, back), ("forward", forwardButton, forward)] {
            let m = pixels.glyph(in: button.frame)
            record(["suite": prefix, "case": name, "state": state, "side": side, "wanted": wanted, "enabled": button.isEnabled,
                    "frame": "\(button.frame)", "capsule": m.capsuleHex, "glyph": m.glyphHex, "contrast": m.contrast])
        }
    }

    // MARK: Helpers

    private var records: [[String: Any]] = []

    private func record(_ row: [String: Any]) {
        records.append(row)
        if let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]), let line = String(data: data, encoding: .utf8) {
            print("NAVDIM \(line)")
        }
    }

    @MainActor
    private func attachRecords(_ name: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: records, options: [.prettyPrinted, .sortedKeys]) else { return }
        records = []
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "navdim-\(name).json"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "pace")], timeout: seconds)
    }

    @MainActor
    private func attach(_ shot: XCUIScreenshot, _ name: String) {
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

/// A screenshot's sRGB pixels, and a glyph's contrast with the glass around it.
private struct Pixels {
    let width: Int
    let height: Int
    let scale: CGFloat
    let bytes: [UInt8]

    @MainActor
    init?(_ shot: XCUIScreenshot, points: CGSize) {
        guard let image = shot.image.cgImage, points.width > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        width = image.width
        height = image.height
        scale = CGFloat(image.width) / points.width
        var data = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = data.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                                          bytesPerRow: image.width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        guard drawn else { return nil }
        bytes = data
    }

    struct Measure {
        var capsule: (r: UInt8, g: UInt8, b: UInt8)
        var glyph: (r: UInt8, g: UInt8, b: UInt8)
        var capsuleLuminance: Double
        var glyphLuminance: Double
        var contrast: Double { (max(capsuleLuminance, glyphLuminance) + 0.05) / (min(capsuleLuminance, glyphLuminance) + 0.05) }
        var contrastText: String { String(format: "%.2f", contrast) }
        var capsuleHex: String { String(format: "#%02x%02x%02x", capsule.r, capsule.g, capsule.b) }
        var glyphHex: String { String(format: "#%02x%02x%02x", glyph.r, glyph.g, glyph.b) }
    }

    /// The glyph centered in `frame` (points): a 24 x 28 pt box around its center, well inside the
    /// capsule. The glass is the box's median pixel; the glyph is the median of the 2 % of pixels
    /// farthest from it (a chevron's stroke covers about 6 %).
    func glyph(in frame: CGRect) -> Measure {
        let box = CGRect(x: frame.midX - 12, y: frame.midY - 14, width: 24, height: 28)
        let x0 = max(0, Int(box.minX * scale)), x1 = min(width, Int(box.maxX * scale))
        let y0 = max(0, Int(box.minY * scale)), y1 = min(height, Int(box.maxY * scale))
        var samples: [(l: Double, p: (r: UInt8, g: UInt8, b: UInt8))] = []
        for y in y0..<max(y0, y1) {
            for x in x0..<max(x0, x1) {
                let i = (y * width + x) * 4
                let p = (r: bytes[i], g: bytes[i + 1], b: bytes[i + 2])
                samples.append((Self.luminance(p), p))
            }
        }
        guard !samples.isEmpty else { return Measure(capsule: (0, 0, 0), glyph: (0, 0, 0), capsuleLuminance: 0, glyphLuminance: 0) }
        let byLuminance = samples.sorted { $0.l < $1.l }
        let glass = byLuminance[byLuminance.count / 2]
        let far = samples.sorted { abs($0.l - glass.l) > abs($1.l - glass.l) }.prefix(max(12, samples.count / 50)).sorted { $0.l < $1.l }
        let ink = far[far.count / 2]
        return Measure(capsule: glass.p, glyph: ink.p, capsuleLuminance: glass.l, glyphLuminance: ink.l)
    }

    /// WCAG relative luminance of an sRGB pixel.
    static func luminance(_ p: (r: UInt8, g: UInt8, b: UInt8)) -> Double {
        func linear(_ c: UInt8) -> Double {
            let v = Double(c) / 255
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(p.r) + 0.7152 * linear(p.g) + 0.0722 * linear(p.b)
    }
}
