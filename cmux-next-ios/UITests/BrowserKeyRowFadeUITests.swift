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
/// on the phone. The row is read at rest, with its first key 8 and 28 pt past the leading edge
/// (`-cmux-mobile-keybar-offset`, DEBUG, which counts from rest), in the middle and at its end,
/// in dark and light. Each state checks:
///
/// - no band or line: just below the keys the bar is one color across the whole screen;
/// - the leading fade is the terminal key row's (classic's 24 pt band, `KeyRowFade`): nothing at
///   rest, three quarters of a key left 6 pt in once it is 8 pt past the edge, a quarter past 24;
/// - the trailing edge, at Hide Keyboard, fades the keys left past it the same way, and not at
///   all once the row is at its end (the last key reads as the first does at rest);
/// - nothing is drawn under Hide Keyboard: its glass reads the same whatever the scroll.
///
/// A faded spot is compared with the same spot of the same capsule unfaded at rest, so the
/// numbers hold whatever the glass's own shading and the device's side inset.
final class BrowserKeyRowFadeUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    @MainActor
    func testEdgesOverALightPage() throws {
        try check(scene: "under-light")
    }

    @MainActor
    func testEdgesOverADarkPage() throws {
        try check(scene: "under-dark")
    }

    /// The localhost error page Aziz saw the bands over: dark, with white capsule buttons.
    @MainActor
    func testEdgesOverAnErrorPage() throws {
        try check(scene: "under-error")
    }

    /// Where the row's capsules sit at rest, in points from the screen's leading edge.
    private struct Geometry {
        /// The first capsule's leading end: the side inset.
        let first: CGFloat
        /// The editing capsule's leading end (the arrows capsule's end plus the 8 pt gap).
        let third: CGFloat
        /// Hide Keyboard's leading edge: where the scroller ends.
        let scrollerEnd: CGFloat

        /// Where the trailing band is read at rest: a spot of key glass under the band, and the
        /// first capsule's spot `reference` pt in from its leading end that matches it unfaded.
        /// Usually 7 pt in from Hide Keyboard, in the editing capsule. On a narrow phone (iPhone
        /// 16e, 390 pt) that capsule starts only 4 pt before Hide Keyboard, so 7 pt in is the gap
        /// between capsules: there the arrows capsule's end, 7 pt in from its trailing end, is
        /// read instead, against the first capsule 7 pt in (the glass is shaded the same at both
        /// ends, as the `.end` check reads it). Nil when no key glass lies under the band.
        var trailingProbe: (x: CGFloat, reference: Int)? {
            let editingIn = Int((scrollerEnd - 7 - third).rounded())
            // A 44 pt capsule's rounded end leaves the sample line (12 pt below its middle) 4 pt in.
            if editingIn >= 6 { return (scrollerEnd - 7, editingIn) }
            let arrowsSpot = third - 8 - 7
            // Within 20 pt of the edge a faded key reads at most 0.83 of itself: still told from unfaded.
            if scrollerEnd - arrowsSpot <= 20 { return (arrowsSpot, 7) }
            return nil
        }
    }

    private enum State: Equatable {
        case rest, past(CGFloat), middle, end

        var name: String {
            switch self {
            case .rest: "rest"
            case let .past(points): "past\(Int(points))"
            case .middle: "middle"
            case .end: "end"
            }
        }
    }

    /// The row's samples: below the glyphs, inside the 44 pt keys (mid + 12 to 15 pt).
    private struct Reading {
        let state: State
        /// The bar's own color, right of Hide Keyboard.
        let background: Double
        /// 5-7 pt inside the scroller's leading edge.
        let leading: Double
        /// Key glass under the trailing band at Hide Keyboard (`Geometry.trailingProbe`).
        let trailing: Double
        /// 6-8 pt inside the last capsule's trailing end (at the row's end).
        let lastEnd: Double
        /// Hide Keyboard's glass, away from its glyph.
        let hide: Double
        /// The largest luma difference along a line just below the keys, across the screen.
        let rowSpread: Double
        /// At rest: the first capsule's glass `n` pt in from its leading end, unfaded.
        let unfaded: [Int: Double]

        /// How much of a key shows at `value`, against the same glass unfaded.
        func shown(_ value: Double, against reference: Double) -> Double {
            (value - background) / max(1, reference - background)
        }
    }

    /// Classic's band (`KeyRowFade`): how much of a key shows `x` pt inside an edge once keys
    /// lie `past` pt beyond it.
    private func expectedShown(past: CGFloat, x: CGFloat) -> Double {
        let alpha = 1 - min(1, max(0, past / 24))
        return 1 - Double((1 - alpha) * max(0, 1 - x / 24))
    }

    @MainActor
    private func check(scene: String) throws {
        for appearance in [XCUIDevice.Appearance.dark, .light] {
            XCUIDevice.shared.appearance = appearance
            let look = appearance == .dark ? "dark" : "light"
            let (rest, geometry) = try reading(scene: scene, look: look, state: .rest, offset: nil, geometry: nil)
            var readings = [rest]
            // `-cmux-mobile-keybar-offset` counts from rest: the first key reaches the edge after `first`.
            let states: [(State, String)] = [(.past(8), "\(geometry.first + 8)"), (.past(28), "\(geometry.first + 28)"),
                                             (.middle, "120"), (.end, "end")]
            for (state, offset) in states {
                readings.append(try reading(scene: scene, look: look, state: state, offset: offset, geometry: geometry).0)
            }
            let probe = geometry.trailingProbe

            var lines = [String(format: "%@ %@ geometry: first %.1f third %.1f scrollerEnd %.1f trailing probe %@ unfaded %@",
                                scene, look, geometry.first, geometry.third, geometry.scrollerEnd,
                                probe.map { String(format: "x %.1f ref %d", $0.x, $0.reference) } ?? "none",
                                rest.unfaded.sorted { $0.key < $1.key }.map { "\($0.key):\(String(format: "%.1f", $0.value))" }
                                    .joined(separator: " "))]
            for r in readings {
                lines.append(String(format: "%@ %@ %@: bg=%.1f lead=%.1f trail=%.1f lastEnd=%.1f hide=%.1f rowSpread=%.1f",
                                    scene, look, r.state.name, r.background, r.leading, r.trailing, r.lastEnd, r.hide, r.rowSpread))
            }
            let numbers = XCTAttachment(string: lines.joined(separator: "\n"))
            numbers.name = "\(scene)-\(look)-fade-numbers"
            numbers.lifetime = .keepAlways
            add(numbers)

            let unfaded = rest.unfaded
            for r in readings {
                let label = "\(scene) \(look) \(r.state.name)"
                // No band: below the keys the bar is its one backing color edge to edge.
                XCTAssertLessThan(r.rowSpread, 14, "\(label): the bar is not one color under the keys (a band or line)")
                // Nothing is drawn under Hide Keyboard.
                XCTAssertEqual(r.hide, rest.hide, accuracy: 4, "\(label): Hide Keyboard changed with the scroll")
                switch r.state {
                case .rest:
                    // The keys' glass shows over the backing, so the fractions below mean something.
                    XCTAssertGreaterThan((unfaded[14] ?? 0) - r.background, 8, "\(label): no key glass found")
                    // At rest no key reaches the leading edge (the side inset), and nothing is drawn there.
                    XCTAssertEqual(r.leading, r.background, accuracy: 6, "\(label): something at the leading edge at rest")
                    // Keys lie past Hide Keyboard: they dissolve into it, 7 pt in about 0.29 left.
                    let probe = try XCTUnwrap(geometry.trailingProbe, "\(label): no key glass under the trailing band at rest")
                    let reference = try XCTUnwrap(unfaded[probe.reference], label)
                    XCTAssertGreaterThan(reference - r.background, 8, "\(label): the trailing probe's reference is not key glass")
                    XCTAssertEqual(r.shown(r.trailing, against: reference),
                                   expectedShown(past: 100, x: geometry.scrollerEnd - probe.x), accuracy: 0.15,
                                   "\(label): keys not faded into Hide Keyboard")
                case let .past(points):
                    // The first capsule `points` past the edge: 6 pt in is `points + 6` into it.
                    let reference = try XCTUnwrap(unfaded[Int(points) + 6], label)
                    XCTAssertEqual(r.shown(r.leading, against: reference), expectedShown(past: points, x: 6), accuracy: 0.12,
                                   "\(label): the leading fade is not classic's (the terminal row's)")
                case .middle:
                    break
                case .end:
                    // The last capsule is whole beside Hide Keyboard: its end reads as the first
                    // capsule's leading end at rest (the glass is shaded the same at both ends).
                    let reference = try XCTUnwrap(unfaded[7], label)
                    XCTAssertGreaterThan(r.shown(r.lastEnd, against: reference), 0.88, "\(label): the last key is faded at the row's end")
                }
            }
        }
    }

    @MainActor
    private func reading(scene: String, look: String, state: State, offset: String?,
                         geometry known: Geometry?) throws -> (Reading, Geometry) {
        let label = "\(scene) \(look) \(state.name)"
        let app = XCUIApplication()
        app.launchArguments += ["-cmux-mobile-browser-events", scene,
                                "-cmuxMobile.settings.horizontalTabs", "YES",
                                "-devswitch.shell.toolbarPlacement", "top",
                                "-devswitch.browser.keybar", "groups",
                                "-cmuxMobile.settings.appearance", look]
        if let offset { app.launchArguments += ["-cmux-mobile-keybar-offset", offset] }
        app.launchArguments += ZeroArm.arguments
        app.launch()
        defer { app.terminate() }

        let page = app.descendants(matching: .any)["browser.stream"]
        XCTAssertTrue(page.waitForExistence(timeout: 30), "\(label): browser page\n\(app.debugDescription)")
        // The synthetic page's picture (its magenta side bars) before the keyboard rises.
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, !Pixels(XCUIScreen.main.screenshot()).isMagenta(x: 1, y: page.frame.minY + 120) {
            pause(0.3)
        }
        let keyboard = app.buttons["browser.keyboard"]
        XCTAssertTrue(keyboard.waitForExistence(timeout: 10), "\(label): Keyboard\n\(app.debugDescription)")
        keyboard.tap()
        let done = app.buttons["browser.key.done"]
        XCTAssertTrue(done.waitForExistence(timeout: 10), "\(label): Hide Keyboard\n\(app.debugDescription)")
        dismissKeyboardTip(app)
        // The offset is applied a second after the row appears; let it settle.
        pause(3)

        let shot = XCUIScreen.main.screenshot()
        let pixels = Pixels(shot)
        let hide = done.frame
        let width = app.windows.firstMatch.frame.width
        let mid = hide.midY
        let keysTop = mid - 22, keysBottom = mid + 22
        // Below the glyphs, inside the keys.
        let low = mid + 12
        let geometry: Geometry
        if let known {
            geometry = known
        } else {
            // A capsule pads its keys by half the 8 pt gap.
            let escape = app.buttons["browser.key.escape"], right = app.buttons["browser.key.right"]
            XCTAssertTrue(escape.exists && right.exists, "\(label): keys\n\(app.debugDescription)")
            geometry = Geometry(first: escape.frame.minX - 4, third: right.frame.maxX + 4 + 8, scrollerEnd: hide.minX)
        }

        attach(try crop(shot.image, CGRect(x: 0, y: keysTop - 30, width: width, height: 104)), "\(scene)-\(look)-\(state.name)-row")
        attach(try crop(shot.image, CGRect(x: 0, y: keysTop - 12, width: 96, height: 68)), "\(scene)-\(look)-\(state.name)-leading")
        attach(try crop(shot.image, CGRect(x: geometry.scrollerEnd - 96, y: keysTop - 12,
                                           width: width - geometry.scrollerEnd + 96, height: 68)),
               "\(scene)-\(look)-\(state.name)-trailing")
        let full = XCTAttachment(screenshot: shot)
        full.name = "\(scene)-\(look)-\(state.name)-screen"
        full.lifetime = .keepAlways
        add(full)

        func sample(_ x: CGFloat) -> Double { pixels.mean(CGRect(x: x - 1, y: low, width: 2, height: 3)) }
        var unfaded: [Int: Double] = [:]
        if state == .rest {
            let probeReference = geometry.trailingProbe.map { [$0.reference] } ?? []
            for n in [7, 14, 34] + probeReference { unfaded[n] = sample(geometry.first + CGFloat(n)) }
        }
        var lastEnd = Double.nan
        let paste = app.buttons["browser.key.paste"]
        if state == .end, paste.exists { lastEnd = sample(paste.frame.maxX + 4 - 7) }

        var lowest = Double.infinity, highest = -Double.infinity
        for x in stride(from: 1.0, to: Double(width) - 1, by: 1) {
            let value = pixels.mean(CGRect(x: x, y: keysBottom + 3, width: 1, height: 2))
            lowest = min(lowest, value)
            highest = max(highest, value)
        }
        let reading = Reading(state: state,
                              background: pixels.mean(CGRect(x: hide.maxX + 4, y: mid - 5, width: 2, height: 10)),
                              leading: sample(6),
                              trailing: geometry.trailingProbe.map { sample($0.x) } ?? .nan,
                              lastEnd: lastEnd,
                              hide: pixels.mean(CGRect(x: hide.minX + 8, y: mid + 10, width: 2, height: 3)),
                              rowSpread: highest - lowest,
                              unfaded: unfaded)
        return (reading, geometry)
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
