import UIKit
import XCTest

/// Aziz, 2026-12-06 (iPhone 17 Pro Max, iOS 26.4.2, dark, a Claude Code terminal): "when a glass shortcut item
/// is highlighted the nearby glass buttons have a reflection of it". With ⌘ armed, ⇧ beside it took a bright
/// white sliver on its left edge; with ⇧ armed, both ⌘ and ⌃ took one on the edge facing it.
///
/// Each modifier key (⌃ ⌥ ⌘ ⇧) is armed in turn, then locked, then two at once, at rest and scrolled, keyboard
/// down and up, light and dark. Every key beside an armed key is read in the 5 pt strip along its edge that faces
/// the armed key: per pixel column, the mean luma over the key's height, against the same columns with nothing
/// armed. The largest column change is the spill; it must stay within the change between two captures with
/// nothing armed (`noise`) plus a small tolerance. The armed key itself must stand out clearly from its rest.
/// Every capture is attached (full screenshot, the row's frames and the numbers as JSON) for the report.
final class TerminalKeyGlassSpillUITests: XCTestCase {
    /// Luma (0-255) a neighbor's edge may change by, over the rest captures' own noise.
    static let tolerance = 2.0
    /// How much brighter (dark row) the armed key's middle must be than at rest.
    static let armedContrast = 60.0

    override func setUp() {
        continueAfterFailure = true
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .dark
    }

    @MainActor
    func testArmedKeysDoNotSpillDarkKeyboardUp() throws {
        try spill(look: "dark", appearance: .dark, keyboard: true, start: nil)
    }

    @MainActor
    func testArmedKeysDoNotSpillDarkKeyboardDown() throws {
        try spill(look: "dark", appearance: .dark, keyboard: false, start: nil)
    }

    /// The app in light appearance. The terminal draws its key row dark in both appearances
    /// (`TerminalViewController`), so this row looks as in dark; it shows light brings no spill back.
    @MainActor
    func testArmedKeysDoNotSpillLight() throws {
        try spill(look: "light", appearance: .light, keyboard: true, start: nil)
    }

    /// The row scrolled 40 pt: ⌃ and most of ⌥ are past the leading edge, ⌘ and ⇧ in view.
    @MainActor
    func testArmedKeysDoNotSpillScrolled() throws {
        try spill(look: "dark", appearance: .dark, keyboard: true, start: "40")
    }

    /// For the step's recording (`video`), dark, keyboard up: each modifier armed and let go, two at once, ⌘
    /// locked, Tab and ⌘ held down (a pressed key lights itself only while held), the joystick dragged and held,
    /// and ⇧ armed with the row scrolled. Each stop attaches a marker (`recording~~N~~WHAT`) whose timestamp
    /// places it in the video.
    @MainActor
    func testRecordingArmPressAndJoystick() throws {
        XCUIDevice.shared.appearance = .dark
        let app = Self.open(look: "dark", start: nil)
        defer { app.terminate() }
        keyRowRaiseKeyboard(app)
        var step = 0
        func mark(_ what: String) {
            step += 1
            keyRowAttachJSON(["step": "\(step)", "what": what], name: "recording~~\(step)~~\(what)")
        }
        func key(_ id: String) -> XCUIElement { app.buttons["terminal.key.\(id)"] }
        for id in Self.modifiers {
            key(id).tap()
            mark("armed-\(id)")
            keyRowSettle(1.2)
            key(id).tap()
            keyRowSettle(0.6)
        }
        key("control").tap()
        keyRowSettle(0.5)
        key("command").tap()
        mark("armed-control+command")
        keyRowSettle(1.2)
        key("control").tap()
        keyRowSettle(0.5)
        key("command").tap()
        keyRowSettle(0.6)
        let locked = Self.lock(key("command"), test: self)
        mark(locked ? "locked-command" : "lock-not-reached")
        keyRowSettle(1.2)
        if locked {
            key("command").tap()
            keyRowSettle(0.6)
        }
        mark("press-tab")
        key("tab").press(forDuration: 1.5)
        keyRowSettle(0.8)
        mark("press-command")
        key("command").press(forDuration: 1.5)
        keyRowSettle(1.2)
        key("command").tap()
        keyRowSettle(0.6)
        // The joystick sits between the keyboard key and the compose key.
        let keyboardKey = key("keyboard").frame, composer = key("composer").frame
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let stick = origin.withOffset(CGVector(dx: (keyboardKey.maxX + composer.minX) / 2, dy: composer.midY))
        mark("joystick")
        stick.press(forDuration: 0.1, thenDragTo: stick.withOffset(CGVector(dx: 36, dy: 0)), withVelocity: .slow, thenHoldForDuration: 1.5)
        keyRowSettle(1)
        keyRowDrag(app, by: -40, velocity: XCUIGestureVelocity(80), hold: 0.6)
        keyRowSettle(1)
        key("shift").tap()
        mark("scrolled-armed-shift")
        keyRowSettle(1.2)
        key("shift").tap()
        keyRowSettle(1)
    }

    // MARK: Reading

    /// One key beside an armed key, read along the edge that faces it.
    struct EdgeReading: Codable {
        let state: String
        let armed: [String]
        let neighbor: String
        /// "left": the neighbor is left of the armed key (its right edge is read), "right": the other way.
        let side: String
        /// The largest change of a column's mean luma in the 5 pt strip, against the row with nothing armed.
        let spill: Double
        /// The strip's mean change.
        let mean: Double
        /// The same reading between two captures with nothing armed.
        let noise: Double
        /// Mean luma change of the gap between the two keys.
        let gap: Double
    }

    struct StateReading: Codable {
        let state: String
        let armed: [String]
        /// Mean luma of each armed key's middle, armed against rest.
        let armedMiddle: [String: [Double]]
        let edges: [EdgeReading]
    }

    struct Capture {
        let shot: XCUIScreenshot
        let keys: [String: CGRect]
        let pixels: RowPixels
    }

    @MainActor
    private func spill(look: String, appearance: XCUIDevice.Appearance, keyboard: Bool, start: String?) throws {
        XCUIDevice.shared.appearance = appearance
        let app = Self.open(look: look, start: start)
        defer { app.terminate() }
        if keyboard { keyRowRaiseKeyboard(app) }
        let tag = "keyboard-\(keyboard ? "up" : "down")\(start.map { "-scrolled-\($0)" } ?? "")"
        let readings = Self.readAll(app, tag: tag, look: look, test: self, singles: Self.modifiers, locked: start == nil ? ["command"] : [],
                                    pairs: start == nil ? [["control", "command"], ["command", "shift"]] : [])
        var checked = 0
        for reading in readings {
            for edge in reading.edges {
                checked += 1
                XCTAssertLessThanOrEqual(edge.spill, edge.noise + Self.tolerance,
                                         "\(look) \(tag) \(reading.state): \(edge.neighbor)'s edge facing \(reading.armed.joined(separator: "+")) changed by \(edge.spill) luma (noise \(edge.noise)): the armed key's glass shows on its neighbor")
            }
            for (key, values) in reading.armedMiddle where values.count == 2 {
                XCTAssertGreaterThan(abs(values[0] - values[1]), Self.armedContrast,
                                     "\(look) \(tag) \(reading.state): \(key) armed is not clearly lit (\(values[0]) against \(values[1]) at rest)")
            }
        }
        XCTAssertGreaterThan(checked, 4, "\(look) \(tag): too few neighbor edges read")
        keyRowAttachJSON(readings, name: "spill~~readings~~\(tag)~~\(look)")
    }

    static let modifiers = ["control", "alt", "command", "shift"]

    /// Arms each of `singles` alone, locks each of `locked`, arms each pair of `pairs`, and reads every key beside
    /// the armed ones against the row with nothing armed.
    @MainActor
    static func readAll(_ app: XCUIApplication, tag: String, look: String, test: XCTestCase, singles: [String], locked: [String],
                        pairs: [[String]]) -> [StateReading] {
        test.keyRowSettle(1.5)
        let rest = capture(app)
        test.keyRowSettle(1)
        let rest2 = capture(app)
        attach(rest, name: "uistate~~keyglass-spill~~\(tag)-rest~~\(look)", test: test)
        var out: [StateReading] = []
        func read(_ state: String, _ armed: [String]) {
            test.keyRowSettle(1.5)
            let now = capture(app)
            attach(now, name: "uistate~~keyglass-spill~~\(tag)-\(state)~~\(look)", test: test)
            out.append(reading(state: state, armed: armed, now: now, rest: rest, rest2: rest2))
        }
        for key in singles where rest.keys[key] != nil {
            app.buttons["terminal.key.\(key)"].tap()
            XCTAssertEqual(app.buttons["terminal.key.\(key)"].value as? String, "armed", "\(look) \(tag): one tap arms \(key)")
            read("armed-\(key)", [key])
            // A second tap after the double-tap interval turns it off.
            test.keyRowSettle(0.6)
            app.buttons["terminal.key.\(key)"].tap()
            test.keyRowSettle(0.8)
        }
        for key in locked where rest.keys[key] != nil {
            guard lock(app.buttons["terminal.key.\(key)"], test: test) else {
                // Locked draws as armed plus an underline; the armed reads above cover its glass.
                test.keyRowAttachJSON(["state": "locked-\(key)", "skipped": "two taps within 0.4 s did not lock it"],
                                      name: "spill~~lock-not-reached~~\(tag)~~\(look)")
                continue
            }
            read("locked-\(key)", [key])
            app.buttons["terminal.key.\(key)"].tap()
            test.keyRowSettle(0.8)
        }
        for pair in pairs where pair.allSatisfy({ rest.keys[$0] != nil }) {
            for key in pair {
                app.buttons["terminal.key.\(key)"].tap()
                test.keyRowSettle(0.6)
            }
            read("armed-\(pair.joined(separator: "+"))", pair)
            for key in pair {
                app.buttons["terminal.key.\(key)"].tap()
                test.keyRowSettle(0.6)
            }
        }
        // Back at rest: nothing left lit.
        test.keyRowSettle(1.5)
        let after = capture(app)
        attach(after, name: "uistate~~keyglass-spill~~\(tag)-rest-after~~\(look)", test: test)
        return out
    }

    /// Locks a modifier: a second tap within `TerminalStickyModifiers.doubleTapInterval` (0.4 s) of the first.
    /// `doubleTap()` first, then two coordinate taps; true once the key says "locked". A try that does not lock
    /// leaves the key off.
    @MainActor
    static func lock(_ key: XCUIElement, test: XCTestCase) -> Bool {
        let tries: [() -> Void] = [
            { key.doubleTap() },
            {
                let point = key.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                point.tap()
                point.tap()
            },
        ]
        for attempt in tries {
            attempt()
            test.keyRowSettle(0.6)
            if key.value as? String == "locked" { return true }
            // Armed (one tap landed) or off: a tap after the interval turns an armed key off.
            for _ in 0..<2 where (key.value as? String).map({ !$0.isEmpty }) ?? false {
                key.tap()
                test.keyRowSettle(0.6)
            }
        }
        return false
    }

    @MainActor
    static func capture(_ app: XCUIApplication) -> Capture {
        let all = RowFrames.read(app, prefix: "terminal.key.")
        let customize = all["terminal.key.customize"] ?? .zero
        var keys: [String: CGRect] = [:]
        for (id, frame) in all where frame.height > 20 && abs(frame.midY - customize.midY) < 2 {
            keys[String(id.dropFirst("terminal.key.".count))] = frame
        }
        let shot = XCUIScreen.main.screenshot()
        return Capture(shot: shot, keys: keys, pixels: RowPixels(shot.image))
    }

    @MainActor
    static func attach(_ capture: Capture, name: String, test: XCTestCase) {
        let full = XCTAttachment(screenshot: capture.shot)
        full.name = name
        full.lifetime = .keepAlways
        test.add(full)
        test.keyRowAttachJSON(capture.keys, name: "frames~~\(name)")
    }

    /// Every key beside an armed key that is not itself armed, read along the edge that faces it.
    static func reading(state: String, armed: [String], now: Capture, rest: Capture, rest2: Capture) -> StateReading {
        let row = now.keys.sorted { $0.value.minX < $1.value.minX }
        var edges: [EdgeReading] = []
        var middles: [String: [Double]] = [:]
        for key in armed {
            guard let index = row.firstIndex(where: { $0.key == key }) else { continue }
            let frame = row[index].value
            let middle = frame.insetBy(dx: 6, dy: 6)
            middles[key] = [now.pixels.mean(middle), rest.pixels.mean(middle)]
            for (offset, side) in [(-1, "left"), (1, "right")] {
                let n = index + offset
                guard n >= 0, n < row.count, !armed.contains(row[n].key) else { continue }
                let neighbor = row[n].value
                // Only a key right beside it: a pinned key past the scroller's fade is not a neighbor.
                let between = side == "left" ? frame.minX - neighbor.maxX : neighbor.minX - frame.maxX
                guard between >= 0, between < 10 else { continue }
                let strip = side == "left"
                    ? CGRect(x: neighbor.maxX - 5, y: neighbor.minY + 1, width: 5, height: neighbor.height - 2)
                    : CGRect(x: neighbor.minX, y: neighbor.minY + 1, width: 5, height: neighbor.height - 2)
                let gap = side == "left"
                    ? CGRect(x: neighbor.maxX, y: neighbor.minY + 1, width: between, height: neighbor.height - 2)
                    : CGRect(x: frame.maxX, y: neighbor.minY + 1, width: between, height: neighbor.height - 2)
                let change = columnChange(now.pixels, rest.pixels, in: strip)
                let noise = columnChange(rest2.pixels, rest.pixels, in: strip)
                let gapChange = between >= 1 ? RowPixels.meanDifference(now.pixels, rest.pixels, in: gap, shift: 0) : 0
                edges.append(EdgeReading(state: state, armed: armed, neighbor: row[n].key, side: side,
                                         spill: change.max, mean: change.mean, noise: noise.max, gap: gapChange))
            }
        }
        return StateReading(state: state, armed: armed, armedMiddle: middles, edges: edges)
    }

    /// Per pixel column of `rect` (points), the column's mean luma in `a` against `b`: the largest and the mean
    /// absolute change.
    static func columnChange(_ a: RowPixels, _ b: RowPixels, in rect: CGRect) -> (max: Double, mean: Double) {
        let scale = a.scale
        let x0 = Int((rect.minX * scale).rounded()), x1 = max(x0 + 1, Int((rect.maxX * scale).rounded()))
        let y0 = Int((rect.minY * scale).rounded()), y1 = max(y0 + 1, Int((rect.maxY * scale).rounded()))
        var largest = 0.0, sum = 0.0
        for x in x0..<x1 {
            var da = 0.0, db = 0.0
            for y in y0..<y1 {
                da += a.luma(x, y)
                db += b.luma(x, y)
            }
            let change = abs(da - db) / Double(y1 - y0)
            largest = max(largest, change)
            sum += change
        }
        return (largest, sum / Double(x1 - x0))
    }

    /// The demo terminal at its prompt, its key row at rest (or `start`, `-cmux-mobile-keybar-offset`).
    @MainActor
    static func open(look: String, start: String?) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-idle",
                                "-cmux-mobile-keybar-reset", "-cmux-mobile-term-no-intro"]
        if let start { app.launchArguments += ["-cmux-mobile-keybar-offset", start] }
        // The app's own appearance setting: the simulator does not follow `XCUIDevice.appearance` on macOS 27 hosts.
        app.launchArguments += ["-cmuxMobile.settings.appearance", look]
        app.launch()
        let customize = app.buttons["terminal.key.customize"]
        XCTAssertTrue(customize.waitForExistence(timeout: 30), "\(look): key row\n\(app.debugDescription)")
        // A start is applied a second after the row appears, and read back and corrected.
        _ = XCTWaiter().wait(for: [XCTestExpectation(description: "settle")], timeout: 3.5)
        return app
    }
}
