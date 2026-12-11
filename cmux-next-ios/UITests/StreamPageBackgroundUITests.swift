import XCTest

/// A streamed page's surroundings (under the top bar and status bar, below and beside the picture)
/// are one steady color, the page's own background as the Mac reads it from the page (`rb.page`
/// `background`), while the page scrolls under a hero image and a sticky dark header. Aziz,
/// 2026-12-07: "it changes colors a lot. it should be a consistent background based off of the html
/// property for the page's background." Before, the screen above the page took the color of each
/// frame's top row: the hero's hues, then the header's dark blue, then the hero again.
///
///     cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA \
///       --arg test --arg ui=StreamPageBackgroundUITests --arg video --artifact artifacts/ios-sim/evidence.zip
///
/// Each case reads the screen above the page (the status bar's row) and the page's own top row in a
/// screenshot every 0.4 s for a few seconds, and keeps each screenshot. `CMUX_PAGE_BG` lines in the
/// log are the color strip over time.
final class StreamPageBackgroundUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    static let white = Pixels.RGB(r: 1, g: 1, b: 1)
    static let dark = Pixels.RGB(r: 15 / 255, g: 17 / 255, b: 21 / 255)

    @MainActor func testA_LightPageOnALightPhone() { steady("page-bg-light", appearance: "light", expect: Self.white) }
    @MainActor func testB_LightPageOnADarkPhone() { steady("page-bg-light", appearance: "dark", expect: Self.white) }
    @MainActor func testC_DarkPageOnALightPhone() { steady("page-bg-dark", appearance: "light", expect: Self.dark) }
    @MainActor func testD_DarkPageOnADarkPhone() { steady("page-bg-dark", appearance: "dark", expect: Self.dark) }

    /// The page switches to its dark theme 6 s after it opens: the color goes from white to the dark
    /// background once (one cross-fade), and never back.
    @MainActor func testE_ThemeSwitchAtRuntime() {
        let (app, page) = open("page-bg-theme", appearance: "light")
        defer { app.terminate() }
        let readings = read(app, page, label: "theme", count: 26)
        var phase = 0  // 0: white, 1: crossing, 2: dark
        var crossing = 0
        for (n, r) in readings.enumerated() {
            if r.edge.distance(to: Self.white) < 0.04 {
                XCTAssertEqual(phase, 0, "theme \(n): white again after the switch (\(r.edge.hex))")
            } else if r.edge.distance(to: Self.dark) < 0.04 {
                phase = 2
            } else {
                // A screenshot inside the cross-fade.
                crossing += 1
                XCTAssertNotEqual(phase, 2, "theme \(n): \(r.edge.hex) after the dark background")
                phase = max(phase, 1)
            }
        }
        XCTAssertLessThanOrEqual(crossing, 1, "at most one frame of the cross-fade: \(readings.map(\.edge.hex))")
        XCTAssertGreaterThanOrEqual(readings.filter { $0.edge.distance(to: Self.white) < 0.04 }.count, 3, "white before the switch")
        XCTAssertGreaterThanOrEqual(readings.filter { $0.edge.distance(to: Self.dark) < 0.04 }.count, 3, "dark after the switch")
        assertThePageMoved(readings, "theme")
    }

    /// A Mac from before `background`: the phone reads the page's top once when it loads and holds
    /// that color while the page scrolls, never following each frame.
    @MainActor func testF_OlderMacHoldsOneColor() {
        let (app, page) = open("page-bg-legacy", appearance: "light")
        defer { app.terminate() }
        let readings = read(app, page, label: "legacy", count: 14)
        guard let first = readings.first?.edge else { return XCTFail("no readings") }
        for (n, r) in readings.enumerated() {
            XCTAssertLessThan(r.edge.distance(to: first), 0.04, "legacy \(n): the held color (\(first.hex)), not \(r.edge.hex)")
        }
        assertThePageMoved(readings, "legacy")
    }

    // MARK: Helpers

    struct Reading {
        var edge: Pixels.RGB
        var page: Pixels.RGB
        var below: Pixels.RGB
    }

    @MainActor
    private func steady(_ scene: String, appearance: String, expect: Pixels.RGB) {
        let (app, page) = open(scene, appearance: appearance)
        defer { app.terminate() }
        let label = "\(scene) \(appearance)"
        let readings = read(app, page, label: label, count: 14)
        for (n, r) in readings.enumerated() {
            XCTAssertLessThan(r.edge.distance(to: expect), 0.04, "\(label) \(n): above the page \(r.edge.hex), the page's background \(expect.hex)")
            XCTAssertLessThan(r.below.distance(to: expect), 0.04, "\(label) \(n): below the page \(r.below.hex), the page's background \(expect.hex)")
        }
        assertThePageMoved(readings, label)
    }

    /// The frames did change along their top (the hero's hues, the header): the steady color above is
    /// not a still page.
    private func assertThePageMoved(_ readings: [Reading], _ label: String) {
        let tops = Set(readings.map { $0.page.hex.prefix(6) })
        XCTAssertGreaterThan(tops.count, 2, "\(label): the page's top row changed while it scrolled: \(readings.map(\.page.hex))")
    }

    @MainActor
    private func open(_ scene: String, appearance: String) -> (XCUIApplication, XCUIElement) {
        XCUIDevice.shared.appearance = appearance == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmux-mobile-no-restore", "-cmuxMobile.setupComplete", "YES",
                                "-cmuxMobile.settings.appearance", appearance,
                                "-AppleInterfaceStyle", appearance == "dark" ? "Dark" : "Light",
                                "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                "-devswitch.shell.toolbarPlacement", "top",
                                "-cmux-mobile-browser-events", scene]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        let page = app.descendants(matching: .any)["browser.stream"]
        XCTAssertTrue(page.waitForExistence(timeout: 20), "\(scene): the streamed page\n\(app.debugDescription)")
        pause(2.5)
        return (app, page)
    }

    /// `count` screenshots 0.4 s apart: the screen above the page (the status bar's row, clear of the
    /// clock and the island), the page's own top row, and the screen below the page.
    @MainActor
    private func read(_ app: XCUIApplication, _ page: XCUIElement, label: String, count: Int) -> [Reading] {
        var readings: [Reading] = []
        let width = app.frame.width, height = app.frame.height
        for n in 0..<count {
            let started = Date()
            let screenshot = app.screenshot()
            let pixels = Pixels(screenshot, points: app.frame.size)
            let edge = pixels.median(y: 3, xs: [0.3, 0.5, 0.7].map { $0 * width })
            let top = pixels.median(y: page.frame.minY + 4, xs: stride(from: 0.15, through: 0.85, by: 0.1).map { $0 * width })
            let below = pixels.median(y: height - 2, xs: [0.04, 0.08, 0.92, 0.96].map { $0 * width })
            readings.append(Reading(edge: edge, page: top, below: below))
            print("CMUX_PAGE_BG \(label) \(n) t=\(String(format: "%.3f", started.timeIntervalSince1970)): edge=\(edge.hex) page=\(top.hex) below=\(below.hex) pageMinY=\(page.frame.minY)")
            let shot = XCTAttachment(screenshot: screenshot)
            shot.name = "page-bg-\(label.replacingOccurrences(of: " ", with: "-"))-\(n)"
            shot.lifetime = .keepAlways
            add(shot)
            let spent = Date().timeIntervalSince(started)
            if spent < 0.4 { pause(0.4 - spent) }
        }
        return readings
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    /// A screenshot's RGBA pixels, read in points.
    struct Pixels {
        struct RGB {
            var r: Double, g: Double, b: Double
            var hex: String { String(format: "#%02x%02x%02x", Int((r * 255).rounded()), Int((g * 255).rounded()), Int((b * 255).rounded())) }
            func distance(to other: RGB) -> Double { max(abs(r - other.r), abs(g - other.g), abs(b - other.b)) }
        }

        let bytes: [UInt8]
        let width: Int
        let height: Int
        let scale: CGFloat

        init(_ screenshot: XCUIScreenshot, points: CGSize) {
            let image = screenshot.image.cgImage!
            width = image.width
            height = image.height
            scale = CGFloat(image.width) / max(1, points.width)
            var data = [UInt8](repeating: 0, count: image.width * image.height * 4)
            data.withUnsafeMutableBytes { raw in
                let context = CGContext(data: raw.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                                        bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                context?.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            }
            bytes = data
        }

        func at(x: CGFloat, y: CGFloat) -> RGB {
            let px = min(width - 1, max(0, Int(x * scale))), py = min(height - 1, max(0, Int(y * scale)))
            let i = (py * width + px) * 4
            return RGB(r: Double(bytes[i]) / 255, g: Double(bytes[i + 1]) / 255, b: Double(bytes[i + 2]) / 255)
        }

        /// Per channel median across `xs` on row `y`.
        func median(y: CGFloat, xs: [CGFloat]) -> RGB {
            let samples = xs.map { at(x: $0, y: y) }
            func mid(_ v: [Double]) -> Double { v.sorted()[v.count / 2] }
            return RGB(r: mid(samples.map(\.r)), g: mid(samples.map(\.g)), b: mid(samples.map(\.b)))
        }
    }
}
