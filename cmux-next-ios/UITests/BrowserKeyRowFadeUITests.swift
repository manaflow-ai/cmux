import UIKit
import XCTest

/// Aziz, 2026-12-04 14:55Z, real iPhone 16 Plus, on a streamed browser page's key bar: "theres a
/// weird line middle of it. also make sure the scroll edge effect is implemented exactly as you
/// have done with the terminal composer bar scroll edge effect. atm it looks awfully incorrect".
/// The bar was clear, with the system's soft edge at both ends and Hide Keyboard as a
/// `safeAreaBar`: the soft edges drew dark rectangles over the page under the bar (a hard line
/// where one ended), and keys slid under Hide Keyboard and out past it.
///
/// The page here (`-cmux-mobile-browser-events under-light|under-dark|under-error`) keeps its
/// first picture when the keyboard rises, so a light, dark or error page runs under the bar, as
/// on the phone. The row is read at rest, scrolled 8 and 28 pt (`-cmux-mobile-keybar-offset`,
/// DEBUG), in the middle and at its end, in dark and light. Each state checks:
///
/// - no band or line: just below the keys the bar is one color across the whole screen;
/// - the leading fade is the terminal key row's (classic's 24 pt band, `KeyRowFade`): nothing at
///   rest, about a quarter faded 6 pt in at 8 pt, about three quarters past the band;
/// - the trailing edge, at Hide Keyboard, fades the same way while more keys lie past it, and
///   not at all once the row is at its end;
/// - nothing is drawn under Hide Keyboard: its glass reads the same whatever the scroll.
final class BrowserKeyRowFadeUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    @MainActor
    func testEdgesOverALightPage() throws {
        try check(scene: "under-light", offsets: [nil, "8", "28", "120", "end"])
    }

    @MainActor
    func testEdgesOverADarkPage() throws {
        try check(scene: "under-dark", offsets: [nil, "8", "28", "120", "end"])
    }

    /// The localhost error page Aziz saw the bands over: dark, with white capsule buttons.
    @MainActor
    func testEdgesOverAnErrorPage() throws {
        try check(scene: "under-error", offsets: [nil, "28", "end"])
    }

    private struct Reading {
        let state: String
        /// The bar's own color, right of Hide Keyboard.
        let background: Double
        /// 5-7 pt inside the scroller's leading edge, below the glyphs.
        let leadingEdge: Double
        /// 5-7 pt inside its trailing edge (at Hide Keyboard), below the glyphs.
        let trailingEdge: Double
        /// 12-14 pt inside it, which at the row's end is inside the last key.
        let trailingInner: Double
        /// A key's unfaded glass, well inside the scroller.
        let glass: Double
        /// Hide Keyboard's glass, away from its glyph.
        let hide: Double
        /// The largest luma difference along a line just below the keys, across the screen.
        let rowSpread: Double

        func fraction(_ value: Double) -> Double { (value - background) / max(1, glass - background) }
    }

    @MainActor
    private func check(scene: String, offsets: [String?]) throws {
        for appearance in [XCUIDevice.Appearance.dark, .light] {
            XCUIDevice.shared.appearance = appearance
            let look = appearance == .dark ? "dark" : "light"
            var readings: [Reading] = []
            for offset in offsets {
                readings.append(try reading(scene: scene, look: look, offset: offset))
            }
            let numbers = XCTAttachment(string: readings.map { r in
                String(format: "%@ %@ %@: bg=%.1f lead=%.1f (%.2f) trail=%.1f (%.2f) trailInner=%.1f (%.2f) glass=%.1f hide=%.1f rowSpread=%.1f",
                       scene, look, r.state, r.background, r.leadingEdge, r.fraction(r.leadingEdge), r.trailingEdge,
                       r.fraction(r.trailingEdge), r.trailingInner, r.fraction(r.trailingInner), r.glass, r.hide, r.rowSpread)
            }.joined(separator: "\n"))
            numbers.name = "\(scene)-\(look)-fade-numbers"
            numbers.lifetime = .keepAlways
            add(numbers)

            for r in readings {
                let label = "\(scene) \(look) \(r.state)"
                // No band: below the keys the bar is its one backing color edge to edge.
                XCTAssertLessThan(r.rowSpread, 14, "\(label): the bar is not one color under the keys (a band or line)")
                // The keys' glass shows over the backing, so the fractions below mean something.
                XCTAssertGreaterThan(r.glass - r.background, 8, "\(label): no key glass found")
                // Nothing is drawn under Hide Keyboard.
                XCTAssertEqual(r.hide, readings[0].hide, accuracy: 4, "\(label): Hide Keyboard changed with the scroll")
                switch r.state {
                case "rest":
                    // At rest no key reaches the leading edge (the side inset), and nothing is drawn there.
                    XCTAssertEqual(r.leadingEdge, r.background, accuracy: 6, "\(label): something at the leading edge at rest")
                case "8":
                    // Classic's ramp at 8 pt: 6 pt into the band, a key keeps about three quarters of its contrast.
                    XCTAssertGreaterThan(r.fraction(r.leadingEdge), 0.55, "\(label): faded too much at 8 pt")
                    XCTAssertLessThan(r.fraction(r.leadingEdge), 0.92, "\(label): no fade at 8 pt")
                case "28":
                    // Past the band: about a quarter left 6 pt in.
                    XCTAssertLessThan(r.fraction(r.leadingEdge), 0.45, "\(label): not faded past the band")
                case "end":
                    // At the end the last key is whole beside Hide Keyboard: no trailing fade.
                    XCTAssertGreaterThan(r.fraction(r.trailingInner), 0.6, "\(label): the last key is faded at the row's end")
                default: break
                }
                if r.state != "end" {
                    // More keys lie past Hide Keyboard: they dissolve into it (never a hard cut).
                    XCTAssertLessThan(r.fraction(r.trailingEdge), 0.45, "\(label): keys cut hard at Hide Keyboard")
                }
            }
        }
    }

    @MainActor
    private func reading(scene: String, look: String, offset: String?) throws -> Reading {
        let state = offset ?? "rest"
        let app = XCUIApplication()
        app.launchArguments += ["-cmux-mobile-browser-events", scene,
                                "-cmuxMobile.settings.horizontalTabs", "YES",
                                "-devswitch.shell.toolbarPlacement", "top",
                                "-devswitch.browser.keybar", "groups",
                                "-cmuxMobile.settings.appearance", look]
        if let offset { app.launchArguments += ["-cmux-mobile-keybar-offset", offset] }
        app.launch()
        defer { app.terminate() }

        let page = app.descendants(matching: .any)["browser.stream"]
        XCTAssertTrue(page.waitForExistence(timeout: 30), "\(scene) \(look) \(state): browser page\n\(app.debugDescription)")
        // The synthetic page's picture (its magenta side bars) before the keyboard rises.
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, !Pixels(XCUIScreen.main.screenshot()).isMagenta(x: 1, y: page.frame.minY + 120) {
            pause(0.3)
        }
        let keyboard = app.buttons["browser.keyboard"]
        XCTAssertTrue(keyboard.waitForExistence(timeout: 10), "\(scene) \(look) \(state): Keyboard\n\(app.debugDescription)")
        keyboard.tap()
        let done = app.buttons["browser.key.done"]
        XCTAssertTrue(done.waitForExistence(timeout: 10), "\(scene) \(look) \(state): Hide Keyboard\n\(app.debugDescription)")
        dismissKeyboardTip(app)
        // The offset is applied a second after the row appears; let it settle.
        pause(3)

        let shot = XCUIScreen.main.screenshot()
        let pixels = Pixels(shot)
        let hide = done.frame
        let width = app.windows.firstMatch.frame.width
        let mid = hide.midY
        let keysTop = mid - 22, keysBottom = mid + 22
        let scrollerEnd = hide.minX
        // Below the glyphs, inside the 44 pt keys.
        let low = mid + 14

        attach(try crop(shot.image, CGRect(x: 0, y: keysTop - 30, width: width, height: 104)), "\(scene)-\(look)-\(state)-row")
        attach(try crop(shot.image, CGRect(x: 0, y: keysTop - 12, width: 96, height: 68)), "\(scene)-\(look)-\(state)-leading")
        attach(try crop(shot.image, CGRect(x: scrollerEnd - 96, y: keysTop - 12, width: width - scrollerEnd + 96, height: 68)),
               "\(scene)-\(look)-\(state)-trailing")
        let full = XCTAttachment(screenshot: shot)
        full.name = "\(scene)-\(look)-\(state)-screen"
        full.lifetime = .keepAlways
        add(full)

        // A key whose glass is well inside the scroller, read below its glyph.
        var glass = Double.nan
        for id in ["escape", "tab", "left", "up", "down", "right", "undo", "selectAll", "cut", "copy", "paste"] {
            let key = app.buttons["browser.key.\(id)"]
            guard key.exists else { continue }
            let frame = key.frame
            if frame.minX >= 32, frame.maxX <= scrollerEnd - 32 {
                glass = pixels.mean(CGRect(x: frame.midX - 1, y: low, width: 2, height: 4))
                break
            }
        }
        var lowest = Double.infinity, highest = -Double.infinity
        for x in stride(from: 1.0, to: Double(width) - 1, by: 1) {
            let value = pixels.mean(CGRect(x: x, y: keysBottom + 3, width: 1, height: 2))
            lowest = min(lowest, value)
            highest = max(highest, value)
        }
        let spread = highest - lowest
        return Reading(state: state,
                       background: pixels.mean(CGRect(x: hide.maxX + 4, y: mid - 5, width: 2, height: 10)),
                       leadingEdge: pixels.mean(CGRect(x: 5, y: low, width: 2, height: 4)),
                       trailingEdge: pixels.mean(CGRect(x: scrollerEnd - 7, y: low, width: 2, height: 4)),
                       // Nearer the keys' center line: at the row's end this is inside the last
                       // capsule's rounded end (8 pt gap, then 4-6 pt in), beside its glyph.
                       trailingInner: pixels.mean(CGRect(x: scrollerEnd - 14, y: mid + 2, width: 2, height: 4)),
                       glass: glass,
                       hide: pixels.mean(CGRect(x: hide.minX + 8, y: mid + 10, width: 2, height: 3)),
                       rowSpread: spread)
    }

    // MARK: Helpers

    @MainActor
    private func attach(_ image: UIImage, _ name: String) {
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func crop(_ image: UIImage, _ rect: CGRect) throws -> UIImage {
        let cg = try XCTUnwrap(image.cgImage)
        let scale = CGFloat(cg.width) / image.size.width
        let pixels = CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale)
            .integral.intersection(CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        return UIImage(cgImage: try XCTUnwrap(cg.cropping(to: pixels)), scale: image.scale, orientation: .up)
    }

    /// A fresh simulator covers its first letter keyboard with the system's one-time
    /// slide-to-type tip: dismissed so the key bar and the keyboard show.
    @MainActor
    private func dismissKeyboardTip(_ app: XCUIApplication) {
        for owner in [app, XCUIApplication(bundleIdentifier: "com.apple.springboard")] {
            let button = owner.buttons["Continue"].firstMatch
            if button.waitForExistence(timeout: 0.5), button.isHittable {
                button.tap()
                pause(0.8)
                return
            }
        }
    }

    /// UI-test pacing between captures (XCTWaiter, no thread sleep).
    @MainActor
    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "pace")], timeout: seconds)
    }
}

/// A screenshot's pixels, read in points.
private struct Pixels {
    let data: [UInt8]
    let width: Int
    let height: Int
    let scale: CGFloat

    @MainActor
    init(_ shot: XCUIScreenshot) {
        let image = shot.image
        guard let cg = image.cgImage else {
            data = []
            width = 0
            height = 0
            scale = 1
            return
        }
        width = cg.width
        height = cg.height
        scale = CGFloat(cg.width) / image.size.width
        var bytes = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
        bytes.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: cg.width, height: cg.height, bitsPerComponent: 8,
                                          bytesPerRow: cg.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        }
        data = bytes
    }

    private func rgb(_ x: Int, _ y: Int) -> (r: Double, g: Double, b: Double)? {
        guard x >= 0, y >= 0, x < width, y < height else { return nil }
        let i = (y * width + x) * 4
        return (Double(data[i]), Double(data[i + 1]), Double(data[i + 2]))
    }

    /// Mean luma (0-255) of the pixels in `rect` (points).
    func mean(_ rect: CGRect) -> Double {
        let x0 = Int((rect.minX * scale).rounded(.down)), x1 = Int((rect.maxX * scale).rounded(.up))
        let y0 = Int((rect.minY * scale).rounded(.down)), y1 = Int((rect.maxY * scale).rounded(.up))
        var sum = 0.0, count = 0.0
        for y in y0..<max(y0 + 1, y1) {
            for x in x0..<max(x0 + 1, x1) {
                guard let c = rgb(x, y) else { continue }
                sum += 0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b
                count += 1
            }
        }
        return count > 0 ? sum / count : .nan
    }

    func isMagenta(x: CGFloat, y: CGFloat) -> Bool {
        guard let c = rgb(Int(x * scale), Int(y * scale)) else { return false }
        return c.r > 180 && c.g < 90 && c.b > 180
    }
}
