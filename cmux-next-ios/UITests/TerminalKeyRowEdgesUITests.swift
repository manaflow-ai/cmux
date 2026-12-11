import UIKit
import XCTest

/// Aziz, 2026-12-04: "the scroll edge effect on the right side of the shortcuts scroll should have
/// the exact same scroll edge effect. Verify this thoroughly on simulator to ensure that the scroll
/// edge effect is the same on both the left and right edge of the shortcuts scroll since they both
/// end at buttons that look similarly".
///
/// The terminal's key row: the keyboard key, joystick and compose key pinned on the left, Customize
/// Keys pinned on the right, the keys scrolling between them. Each edge of the scroller fades keys
/// over classic's 24 pt band while keys lie past it (`KeyRowFade`): not at all at that edge's rest,
/// fully once 24 pt of keys lie past it. The two edges are mirror images.
///
/// The row starts at rest, with keys 6, 12 and 18 pt past the leading edge (`past-N`), 12 and 60 pt
/// from rest, 6, 12 and 18 pt past the trailing edge (`end-N`) and at its end
/// (`-cmux-mobile-keybar-offset`, DEBUG), and is read with the keyboard down, then up. Each start is
/// launched twice: as drawn, and with neither edge drawn (`-cmux-mobile-keybar-edges hidden`), the
/// reference. In each pixel column of each 24 pt band, how much of the keys shows is
/// (drawn - backing) / (reference - backing); an edge's strength is that profile's fit to classic's
/// ramp (1 at the edge, 0 at 24 pt), which must be the strength classic gives the edge's distance,
/// and the mirrored starts' strengths must agree. Real drags (a little, the middle, flung to the end,
/// back a little, flung home) are each launched again at the distance they reached and must show the
/// same row. Also: the 4 pt gaps beside both pinned keys, the 12 pt side insets, nothing drawn on
/// the pinned keys or outside the bands. Dark and light. Every capture is attached (full screenshot,
/// the row's frames as JSON, the numbers) for the offline report. Neither pinned key may change
/// with the fade beside it. `testRecordingRestToEndAndBack` drags the row slowly end to end for the
/// step's recording (`video`).
///
/// The demo terminal starts at its prompt with no scripted commands (`-cmux-mobile-term-no-intro`):
/// the keys are Liquid Glass and take on what lies behind them, so a terminal still typing its intro
/// made a drawn launch and its reference differ by about 2 luma in light (2026-12-05, iPhone 16 Plus).
final class TerminalKeyRowEdgesUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .dark
    }

    @MainActor
    func testEdgesMirrorDark() throws {
        try edges(look: "dark", appearance: .dark)
    }

    @MainActor
    func testEdgesMirrorLight() throws {
        try edges(look: "light", appearance: .light)
    }

    @MainActor
    func testDragsDark() throws {
        try drags(look: "dark", appearance: .dark, keyboard: false)
    }

    @MainActor
    func testDragsDarkKeyboardUp() throws {
        try drags(look: "dark", appearance: .dark, keyboard: true)
    }

    @MainActor
    func testDragsLight() throws {
        try drags(look: "light", appearance: .light, keyboard: false)
    }

    /// For the recording (`video`): the row dragged slowly from rest to its end and back, a key's
    /// width at a time, keyboard down then up. Each stop attaches its frames (`recording~~N`), whose
    /// timestamps place it in the video.
    @MainActor
    func testRecordingRestToEndAndBack() throws {
        XCUIDevice.shared.appearance = .dark
        let app = keyRowOpen(look: "dark", start: nil, hidden: false)
        defer { app.terminate() }
        var step = 0
        for keyboard in [false, true] {
            if keyboard { keyRowRaiseKeyboard(app) }
            for direction in [-1.0, 1.0] {
                for _ in 0..<40 {
                    let before = Frames(app)
                    keyRowDrag(app, by: CGFloat(direction) * 60, velocity: XCUIGestureVelocity(90), hold: 0.5)
                    keyRowSettle(0.4)
                    let after = Frames(app)
                    step += 1
                    keyRowAttachJSON(after, name: "recording~~\(step)~~\(keyboard ? "up" : "down")")
                    let atEnd = direction < 0
                        ? (after.keys["hide-chrome"].map { after.customize.minX - $0.maxX > 3 } ?? false)
                        : (after.keys["control"].map { $0.minX - after.composer.maxX > 3 } ?? false)
                    if atEnd || after.keys == before.keys { break }
                }
                keyRowSettle(1)
            }
        }
    }

    // MARK: Starts

    /// The fade's strength classic gives an edge with `distance` points of keys past it
    /// (`KeyRowFade.tracked`, `leadingEdgeAlpha`): 0 at rest, 1 from 24 pt on.
    private static func strength(distance: CGFloat) -> Double {
        Double(min(24, max(0, (distance * 2).rounded() / 2)) / 24)
    }

    @MainActor
    private func edges(look: String, appearance: XCUIDevice.Appearance) throws {
        XCUIDevice.shared.appearance = appearance
        // name, -cmux-mobile-keybar-offset, the mirrored start's name.
        let starts: [(String, String?, String?)] = [
            ("rest", nil, "end"), ("end", "end", "rest"),
            ("past-6", "past-6", "end-6"), ("past-12", "past-12", "end-12"), ("past-18", "past-18", "end-18"),
            ("from-rest-12", "12", nil), ("mid-60", "60", nil),
            ("end-18", "end-18", "past-18"), ("end-12", "end-12", "past-12"), ("end-6", "end-6", "past-6"),
        ]
        var readings: [String: Reading] = [:]
        var rest: [Bool: Frames] = [:], end: [Bool: Frames] = [:]
        for (name, start, _) in starts {
            let drawn = try launch(look: look, name: name, start: start, hidden: false, keyboard: true)
            let reference = try launch(look: look, name: name, start: start, hidden: true, keyboard: true)
            for (index, up) in [false, true].enumerated() {
                guard index < drawn.count, index < reference.count else { continue }
                if name == "rest" { rest[up] = drawn[index].frames }
                if name == "end" { end[up] = drawn[index].frames }
                let reading = read(drawn[index], against: reference[index], rest: rest[up], end: end[up])
                readings["\(name)-\(up ? "up" : "down")"] = reading
                check(reading, label: "\(look) \(name) keyboard \(up ? "up" : "down")", start: name)
            }
        }
        // The mirrored starts fade the two edges alike.
        for (name, _, mirror) in starts {
            guard let mirror else { continue }
            for keyboard in ["down", "up"] {
                guard let a = readings["\(name)-\(keyboard)"], let b = readings["\(mirror)-\(keyboard)"],
                      let lead = a.leading, let trail = b.trailing else { continue }
                XCTAssertEqual(lead.strength, trail.strength, accuracy: 0.03,
                               "\(look) keyboard \(keyboard): \(name)'s leading edge and \(mirror)'s trailing edge fade differently")
                // Column by column, points in from each edge.
                let leadColumns = lead.profile.sorted { $0.x < $1.x }, trailColumns = trail.profile.sorted { $0.x < $1.x }
                let pairs = zip(leadColumns, trailColumns).compactMap { l, t -> Double? in
                    guard let l = l.shown, let t = t.shown else { return nil }
                    return abs(l - t)
                }
                if !pairs.isEmpty {
                    XCTAssertLessThan(pairs.reduce(0, +) / Double(pairs.count), 0.04,
                                      "\(look) keyboard \(keyboard): \(name)'s leading profile is not \(mirror)'s trailing one mirrored")
                }
            }
        }
        keyRowAttachJSON(readings, name: "\(look)-edges-readings")
    }

    /// The row at an edge's rest has no fade there; keys past an edge fade by classic's strength
    /// for their distance; nothing else in the row changes.
    private func check(_ r: Reading, label: String, start: String) {
        XCTAssertGreaterThan(r.contrast, 8, "\(label): no key glass over the backing to read")
        if let lead = r.leading {
            XCTAssertEqual(lead.strength, lead.expected, accuracy: 0.05,
                           "\(label): leading fade \(lead.strength) at \(lead.distance) pt past the edge, classic's is \(lead.expected)")
            XCTAssertLessThan(lead.rms, 0.05, "\(label): the leading fade is not classic's 24 pt ramp")
        } else {
            XCTFail("\(label): no keys to read in the leading band")
        }
        if let trail = r.trailing {
            XCTAssertEqual(trail.strength, trail.expected, accuracy: 0.05,
                           "\(label): trailing fade \(trail.strength) at \(trail.distance) pt past the edge, classic's is \(trail.expected)")
            XCTAssertLessThan(trail.rms, 0.05, "\(label): the trailing fade is not classic's 24 pt ramp")
        } else {
            XCTFail("\(label): no keys to read in the trailing band")
        }
        XCTAssertLessThan(r.outsideBands, 1, "\(label): the row differs outside the bands")
        // Neither pinned key takes on the fade beside it (Customize Keys drawn above the scroller lensed
        // the fading keys into its rim, 2026-12-05).
        XCTAssertLessThan(r.composerChange, 0.5, "\(label): the compose key changed with the fade beside it")
        XCTAssertLessThan(r.customizeChange, 0.5, "\(label): Customize Keys changed with the fade beside it")
        XCTAssertLessThan(abs(r.alignment), 0.34, "\(label): the reference launch is not at the same scroll")
        XCTAssertEqual(r.frames.keyboardKey.minX - r.frames.window.minX, 12, accuracy: 0.5, "\(label): left inset")
        XCTAssertEqual(r.frames.window.maxX - r.frames.customize.maxX, 12, accuracy: 0.5, "\(label): right inset")
        if start == "rest", let first = r.frames.keys["control"] {
            XCTAssertEqual(first.minX - r.frames.composer.maxX, 4, accuracy: 0.5, "\(label): gap after the compose key")
        }
        if start == "end", let last = r.frames.keys["hide-chrome"] {
            XCTAssertEqual(r.frames.customize.minX - last.maxX, 4, accuracy: 0.5, "\(label): gap before Customize Keys")
        }
        if start.hasPrefix("past-"), let points = Double(start.dropFirst(5)), let lead = r.leading {
            XCTAssertEqual(lead.distance, points, accuracy: 0.5, "\(label): keys past the leading edge")
        }
        if start.hasPrefix("end-"), let points = Double(start.dropFirst(4)), let trail = r.trailing {
            XCTAssertEqual(trail.distance, points, accuracy: 0.5, "\(label): keys past the trailing edge")
        }
    }

    // MARK: Drags

    @MainActor
    private func drags(look: String, appearance: XCUIDevice.Appearance, keyboard: Bool) throws {
        XCUIDevice.shared.appearance = appearance
        let kbd = keyboard ? "up" : "down"
        let app = keyRowOpen(look: look, start: nil, hidden: false)
        if keyboard { keyRowRaiseKeyboard(app) }
        keyRowSettle(2)
        var captured: [(String, Capture)] = []
        func snap(_ name: String) {
            keyRowSettle(1.5)
            let capture = Capture(app: app, look: look, name: "drag-\(kbd)-\(name)", hidden: false)
            keyRowAttach(capture)
            captured.append((name, capture))
        }
        snap("0-rest")
        let restFrames = captured[0].1.frames
        let row = restFrames.scroller
        func drag(by dx: CGFloat, velocity: XCUIGestureVelocity, hold: TimeInterval) {
            keyRowDrag(app, by: dx, velocity: velocity, hold: hold)
        }
        // A little: the leading band ramps in.
        drag(by: -26, velocity: XCUIGestureVelocity(60), hold: 0.8)
        snap("1-little")
        // The middle: both bands full.
        drag(by: -90, velocity: XCUIGestureVelocity(120), hold: 0.8)
        snap("2-middle")
        // Flung to the end.
        for _ in 0..<10 {
            drag(by: -(row.width - 80), velocity: .fast, hold: 0)
            keyRowSettle(1.2)
            let frames = Frames(app)
            if let last = frames.keys["hide-chrome"], frames.customize.minX - last.maxX > 3 { break }
        }
        snap("3-end")
        // Back a little: the trailing band ramps in.
        drag(by: 26, velocity: XCUIGestureVelocity(60), hold: 0.8)
        snap("4-back")
        // Flung home.
        for _ in 0..<10 {
            drag(by: row.width - 80, velocity: .fast, hold: 0)
            keyRowSettle(1.2)
            let frames = Frames(app)
            if let first = frames.keys["control"], first.minX - frames.composer.maxX > 3 { break }
        }
        snap("5-home")
        XCTAssertEqual(app.keyboards.firstMatch.exists, keyboard, "\(look) drags: the keyboard changed during the drags")
        app.terminate()

        // Each drag's row against the row launched at the same distance, drawn and hidden.
        var readings: [String: Reading] = [:]
        var endFrames: Frames?
        for (name, capture) in captured {
            let lead = distancePastLeading(capture.frames, rest: restFrames)
            let trail = endFrames.flatMap { distancePastTrailing(capture.frames, end: $0) }
                ?? capture.frames.keys["hide-chrome"].map { $0.maxX - capture.frames.scroller.maxX }
            let start: String?
            if let lead, lead <= -3.5 { start = nil }
            else if let trail, trail <= -3.5 { start = "end" }
            else if let lead { start = String(format: "past-%.3f", lead) }
            else if let trail { start = String(format: "end-%.3f", trail) }
            else { XCTFail("\(look) drag \(name): no key to place the row by"); continue }
            let drawn = try launch(look: look, name: "drag-\(kbd)-\(name)-relaunch", start: start, hidden: false, keyboard: keyboard)
            let reference = try launch(look: look, name: "drag-\(kbd)-\(name)-relaunch", start: start, hidden: true, keyboard: keyboard)
            guard let again = drawn.last, let hidden = reference.last else { continue }
            if start == "end" { endFrames = again.frames }
            let label = "\(look) drag \(name) keyboard \(kbd)"
            // The dragged row is the row launched at its distance, faded alike.
            let difference = RowPixels.meanDifference(capture.pixels, again.pixels, in: capture.frames.scroller,
                                                      shift: again.frames.offset(from: capture.frames, scale: capture.pixels.scale))
            XCTAssertLessThan(difference, 2.5, "\(label): the dragged row differs from the row launched at its distance (\(start ?? "rest"))")
            var reading = read(capture, against: hidden, rest: restFrames, end: endFrames)
            reading.dragDifference = difference
            readings[name] = reading
            check(reading, label: label, start: start.map { $0.hasPrefix("past-") || $0.hasPrefix("end-") ? "drag" : $0 } ?? "rest")
        }
        // The leading band ramped in after a little, both were full in the middle, the trailing
        // ramped in on the way back.
        if let little = readings["1-little"]?.leading { XCTAssertGreaterThan(little.distance, 0, "\(look): the first drag scrolled") }
        if let middle = readings["2-middle"] {
            XCTAssertGreaterThan(middle.leading?.strength ?? 0, 0.85, "\(look): leading full in the middle")
            XCTAssertGreaterThan(middle.trailing?.strength ?? 0, 0.85, "\(look): trailing full in the middle")
        }
        keyRowAttachJSON(readings, name: "\(look)-drags-\(kbd)-readings")
    }

    private func distancePastLeading(_ now: Frames, rest: Frames) -> CGFloat? {
        // At rest the first key is 4 pt inside the edge; any key shown in both says how far the row moved.
        let moved = now.keys.compactMap { key, frame in rest.keys[key].map { $0.minX - frame.minX } }.sorted()
        return moved.isEmpty ? nil : moved[moved.count / 2] - 4
    }

    private func distancePastTrailing(_ now: Frames, end: Frames) -> CGFloat? {
        let moved = now.keys.compactMap { key, frame in end.keys[key].map { frame.maxX - $0.maxX } }.sorted()
        return moved.isEmpty ? nil : moved[moved.count / 2] - 4
    }

    // MARK: Launch and capture




    /// The row launched at `start`: keyboard down, then (with `keyboard`) up.
    @MainActor
    private func launch(look: String, name: String, start: String?, hidden: Bool, keyboard: Bool) throws -> [Capture] {
        let app = keyRowOpen(look: look, start: start, hidden: hidden)
        defer { app.terminate() }
        var out: [Capture] = []
        let down = Capture(app: app, look: look, name: "\(name)-down", hidden: hidden)
        keyRowAttach(down)
        out.append(down)
        if keyboard {
            keyRowRaiseKeyboard(app)
            let up = Capture(app: app, look: look, name: "\(name)-up", hidden: hidden)
            keyRowAttach(up)
            XCTAssertTrue(up.frames.keyboardUp, "\(look) \(name): no keyboard on screen")
            out.append(up)
        }
        return out
    }


    // MARK: Reading the bands

    /// One edge's band: per pixel column, how much of the keys shows (nil over the backing).
    struct Band: Codable {
        struct Column: Codable {
            /// Points in from the scroller's edge (the column's middle).
            let x: Double
            let shown: Double?
            /// Mean luma of the column over the keys' height, drawn and reference.
            let drawn: Double
            let reference: Double
        }

        /// Points of keys past the edge (999: farther than the row shows).
        let distance: Double
        /// Classic's strength for that distance.
        let expected: Double
        /// The profile's least-squares strength against classic's ramp, and its residual.
        let strength: Double
        let rms: Double
        let profile: [Column]
    }

    struct Reading: Codable {
        let frames: Frames
        let backing: Double
        /// The keys' glass over the backing, in the reference.
        let contrast: Double
        let leading: Band?
        let trailing: Band?
        /// Mean luma difference, drawn against reference, in the scroller outside both bands.
        let outsideBands: Double
        /// Mean luma difference, drawn against reference, over the compose key and over Customize Keys.
        let composerChange: Double
        let customizeChange: Double
        /// The reference's scroll against the drawn one's, in points.
        let alignment: Double
        var dragDifference: Double?
    }

    private func read(_ drawn: Capture, against reference: Capture, rest: Frames?, end: Frames?) -> Reading {
        let f = drawn.frames
        // The reference's keys sit `shift` pixels right of the drawn ones' (0 when both launched alike).
        let shift = reference.frames.offset(from: f, scale: drawn.pixels.scale)
        let keyRows = CGRect(x: 0, y: f.composer.minY + 1, width: 0, height: f.composer.height - 2)
        // The backing: the 6 pt gap after the pinned keyboard key.
        let backing = drawn.pixels.mean(CGRect(x: f.keyboardKey.maxX + 1.5, y: keyRows.minY, width: 3, height: keyRows.height))
        let lead = rest.flatMap { distancePastLeading(f, rest: $0) } ?? 999
        let trailFromEnd = end.flatMap { distancePastTrailing(f, end: $0) }
        let trail = trailFromEnd ?? f.keys["hide-chrome"].map { $0.maxX - f.scroller.maxX } ?? 999
        func band(leading: Bool, distance: CGFloat) -> Band? {
            let scale = drawn.pixels.scale
            let edge = leading ? f.scroller.minX : f.scroller.maxX
            let y0 = Int((keyRows.minY * scale).rounded(.up)), y1 = Int((keyRows.maxY * scale).rounded(.down))
            let x0 = Int(((leading ? edge : edge - 24) * scale).rounded()), x1 = Int(((leading ? edge + 24 : edge) * scale).rounded())
            var columns: [Band.Column] = []
            for px in x0..<x1 {
                var num = 0.0, den = 0.0, sumD = 0.0, sumR = 0.0
                for py in y0..<y1 {
                    let d = drawn.pixels.luma(px, py) - backing
                    let r = reference.pixels.luma(px + shift, py) - backing
                    num += d * r
                    den += r * r
                    sumD += d
                    sumR += r
                }
                let rows = Double(max(1, y1 - y0))
                let middle = (Double(px) + 0.5) / Double(scale)
                let x = leading ? middle - Double(edge) : Double(edge) - middle
                // Over the backing (a gap) the column says nothing.
                let shown: Double? = den / rows > 36 ? num / den : nil
                columns.append(Band.Column(x: x, shown: shown, drawn: sumD / rows + backing, reference: sumR / rows + backing))
            }
            let ramp = columns.compactMap { c -> (Double, Double)? in
                guard let shown = c.shown, c.x < 23 else { return nil }
                return (max(0, 1 - c.x / 24), 1 - shown)
            }
            guard ramp.count >= 6 else { return nil }
            let weights = ramp.reduce(0.0) { $0 + $1.0 * $1.0 }
            let strength = ramp.reduce(0.0) { $0 + $1.0 * $1.1 } / max(1e-9, weights)
            let rms = (ramp.reduce(0.0) { $0 + ($1.1 - strength * $1.0) * ($1.1 - strength * $1.0) } / Double(ramp.count)).squareRoot()
            return Band(distance: Double(distance), expected: Self.strength(distance: distance),
                        strength: strength, rms: rms, profile: columns)
        }
        // The scroller away from both bands, and the pinned keys either side.
        let inner = CGRect(x: f.scroller.minX + 26, y: keyRows.minY, width: max(0, f.scroller.width - 52), height: keyRows.height)
        let outside = RowPixels.meanDifference(drawn.pixels, reference.pixels, in: inner, shift: shift)
        let composerChange = RowPixels.meanDifference(drawn.pixels, reference.pixels, in: f.composer, shift: 0)
        let customizeChange = RowPixels.meanDifference(drawn.pixels, reference.pixels, in: f.customize, shift: 0)
        let contrast = reference.pixels.mean(inner) - backing
        let alignment = Double(shift) / Double(drawn.pixels.scale)
        return Reading(frames: f, backing: backing, contrast: abs(contrast),
                       leading: band(leading: true, distance: lead), trailing: band(leading: false, distance: trail),
                       outsideBands: outside, composerChange: composerChange, customizeChange: customizeChange,
                       alignment: alignment, dragDifference: nil)
    }
}

/// The key row's launch, drag and capture helpers, shared by TerminalKeyRowEdgesUITests and
/// TerminalKeyRowEdgesCaptureUITests.
extension XCTestCase {
    @MainActor
    func keyRowOpen(look: String, start: String?, hidden: Bool) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-idle",
                                "-cmux-mobile-keybar-reset", "-cmux-mobile-term-no-intro"]
        if let start { app.launchArguments += ["-cmux-mobile-keybar-offset", start] }
        if hidden { app.launchArguments += ["-cmux-mobile-keybar-edges", "hidden"] }
        app.launchArguments += ZeroArm.arguments
        app.launch()
        let customize = app.buttons["terminal.key.customize"]
        XCTAssertTrue(customize.waitForExistence(timeout: 30), "\(look): key row\n\(app.debugDescription)")
        // The start is applied a second after the row appears, and read back and corrected.
        keyRowSettle(3.5)
        return app
    }

    /// One drag of the row by `dx` points, on the keys' line where the row is now (the keyboard
    /// moves it), from a key near the end the drag leaves: the scroller takes the pan, so no key is
    /// pressed. (A drag in the lift room above the keys reaches the terminal, whose tap raises the
    /// keyboard: the first run's keyboard-down drags, 2026-12-05.)
    @MainActor
    func keyRowDrag(_ app: XCUIApplication, by dx: CGFloat, velocity: XCUIGestureVelocity, hold: TimeInterval) {
        let row = Frames(app)
        let x = dx < 0 ? row.scroller.maxX - 30 : row.scroller.minX + 30
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let from = origin.withOffset(CGVector(dx: x, dy: row.composer.midY))
        let to = origin.withOffset(CGVector(dx: x + dx, dy: row.composer.midY))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: velocity, thenHoldForDuration: hold)
    }

    @MainActor
    func keyRowRaiseKeyboard(_ app: XCUIApplication) {
        app.buttons["terminal.key.keyboard"].tap()
        _ = app.keyboards.firstMatch.waitForExistence(timeout: 6)
        keyRowSettle(2)
    }

    func keyRowSettle(_ seconds: TimeInterval) {
        _ = XCTWaiter().wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }

    @MainActor
    func keyRowAttach(_ capture: Capture) {
        // Drawn stills are named for the UX parity step (base against head); the references are not.
        let full = XCTAttachment(screenshot: capture.shot)
        full.name = capture.hidden ? "reference~~\(capture.name)~~\(capture.look)"
            : "uistate~~keyrow-edges~~\(capture.name)~~\(capture.look)"
        full.lifetime = .keepAlways
        add(full)
        keyRowAttachJSON(capture.frames, name: "frames~~\(capture.hidden ? "reference" : "drawn")~~\(capture.name)~~\(capture.look)")
    }

    @MainActor
    func keyRowAttachJSON(_ value: some Encodable, name: String) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value) else { return XCTFail("\(name): not encodable") }
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

/// The row's frames at one moment (one accessibility snapshot), in points.
struct Frames: Codable {
    let window: CGRect
    let keyboardKey: CGRect
    let composer: CGRect
    let customize: CGRect
    /// The scroller: from the compose key to Customize Keys.
    let scroller: CGRect
    /// The scroller's keys on screen, by identifier (`terminal.key.` dropped).
    let keys: [String: CGRect]
    let keyboardUp: Bool

    @MainActor
    init(_ app: XCUIApplication) {
        var all = RowFrames.read(app, prefix: "terminal.key.")
        func take(_ key: String) -> CGRect { all.removeValue(forKey: "terminal.key.\(key)") ?? .zero }
        keyboardKey = take("keyboard")
        composer = take("composer")
        customize = take("customize")
        all.removeValue(forKey: "terminal.key.joystick")
        var keys: [String: CGRect] = [:]
        for (id, frame) in all where frame.height > 20 && abs(frame.midY - composer.midY) < 2 {
            keys[String(id.dropFirst("terminal.key.".count))] = frame
        }
        self.keys = keys
        window = app.windows.firstMatch.frame
        scroller = CGRect(x: composer.maxX, y: composer.minY, width: max(0, customize.minX - composer.maxX), height: composer.height)
        keyboardUp = app.keyboards.firstMatch.exists
    }

    /// How many pixels `self`'s keys sit right of `other`'s, by the keys both show.
    func offset(from other: Frames, scale: CGFloat) -> Int {
        let moved = keys.compactMap { key, frame in other.keys[key].map { frame.minX - $0.minX } }.sorted()
        guard !moved.isEmpty else { return 0 }
        return Int((moved[moved.count / 2] * scale).rounded())
    }
}

/// One screenshot of the row, its frames and its pixels.
struct Capture {
    let shot: XCUIScreenshot
    let frames: Frames
    let pixels: RowPixels
    let look: String
    let name: String
    let hidden: Bool

    @MainActor
    init(app: XCUIApplication, look: String, name: String, hidden: Bool) {
        frames = Frames(app)
        shot = XCUIScreen.main.screenshot()
        pixels = RowPixels(shot.image)
        self.look = look
        self.name = name
        self.hidden = hidden
    }
}

/// A screenshot's pixels, read as luma (0-255).
struct RowPixels {
    let data: [UInt8]
    let width: Int
    let height: Int
    let scale: CGFloat

    init(_ image: UIImage) {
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

    func luma(_ x: Int, _ y: Int) -> Double {
        guard x >= 0, y >= 0, x < width, y < height else { return 0 }
        let i = (y * width + x) * 4
        return 0.2126 * Double(data[i]) + 0.7152 * Double(data[i + 1]) + 0.0722 * Double(data[i + 2])
    }

    /// Mean luma of the pixels in `rect` (points).
    func mean(_ rect: CGRect) -> Double {
        let x0 = Int((rect.minX * scale).rounded()), x1 = max(x0 + 1, Int((rect.maxX * scale).rounded()))
        let y0 = Int((rect.minY * scale).rounded()), y1 = max(y0 + 1, Int((rect.maxY * scale).rounded()))
        var sum = 0.0
        for y in y0..<y1 { for x in x0..<x1 { sum += luma(x, y) } }
        return sum / Double((x1 - x0) * (y1 - y0))
    }

    /// Mean absolute luma difference of `a` and `b` in `rect` (points), `b` read `shift` pixels
    /// right of `a` (the same keys at another scroll).
    static func meanDifference(_ a: RowPixels, _ b: RowPixels, in rect: CGRect, shift: Int) -> Double {
        let scale = a.scale
        let x0 = Int((rect.minX * scale).rounded()), x1 = max(x0 + 1, Int((rect.maxX * scale).rounded()))
        let y0 = Int((rect.minY * scale).rounded()), y1 = max(y0 + 1, Int((rect.maxY * scale).rounded()))
        var sum = 0.0
        for y in y0..<y1 { for x in x0..<x1 { sum += abs(a.luma(x, y) - b.luma(x + shift, y)) } }
        return sum / Double((x1 - x0) * (y1 - y0))
    }
}
