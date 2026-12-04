import XCTest

/// Aziz, 2026-12-03, on the terminal composer's send button (17 Pro Max, dark): "It seems like the send
/// button with an arrow here is liquid glass itself. The white send button should not be liquid glass,
/// just a normal material."
///
/// The send circle is one plain fill: a ring of points between the arrow and the circle's edge has a
/// single tone (Liquid Glass draws a lit rim and refracts what is under it, so its ring varies). Shoots
/// the dock and the send circle, zoomed, in dark and light: keyboard down and empty, keyboard up with a
/// draft, keyboard down with the draft kept, and after the send.
final class TerminalSendPlainFillUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    func testSendPlainFillDark() throws {
        try walk(look: "dark", appearance: .dark)
    }

    @MainActor
    func testSendPlainFillLight() throws {
        try walk(look: "light", appearance: .light)
    }

    @MainActor
    private func walk(look: String, appearance: XCUIDevice.Appearance) throws {
        XCUIDevice.shared.appearance = appearance
        defer { XCUIDevice.shared.appearance = .dark }
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-idle"]
        app.launch()
        defer { app.terminate() }

        let field = app.textViews["terminal.composer.field"]
        let send = app.buttons["terminal.composer.send"]
        let keyboardKey = app.buttons["terminal.key.keyboard"]
        XCTAssertTrue(field.waitForExistence(timeout: 30), "\(look): the composer field\n\(app.debugDescription)")
        XCTAssertTrue(send.waitForExistence(timeout: 10), "\(look): the send button")
        Thread.sleep(forTimeInterval: 1.5)
        try record(app, send, look: look, state: "kbd-down-empty")

        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "\(look): the keyboard comes up")
        field.typeText("echo hi")
        Thread.sleep(forTimeInterval: 1)
        try record(app, send, look: look, state: "kbd-up-typed")

        // The key row's keyboard key puts the keyboard down; the draft stays.
        if keyboardKey.exists, keyboardKey.isHittable { keyboardKey.tap() }
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 10), "\(look): the keyboard goes down")
        Thread.sleep(forTimeInterval: 1)
        try record(app, send, look: look, state: "kbd-down-typed")

        send.tap()
        Thread.sleep(forTimeInterval: 1)
        try record(app, send, look: look, state: "sent")
    }

    /// The screen, the send circle zoomed and its ring's tones; fails when the ring is not one tone.
    @MainActor
    private func record(_ app: XCUIApplication, _ send: XCUIElement, look: String, state: String) throws {
        let screen = app.screenshot()
        let shot = XCTAttachment(screenshot: screen)
        shot.name = "\(look)-\(state)"
        shot.lifetime = .keepAlways
        add(shot)
        guard send.exists else {
            XCTFail("\(look) \(state): no send button")
            return
        }
        let circle = send.screenshot()
        let zoom = XCTAttachment(screenshot: circle)
        zoom.name = "\(look)-\(state)-send"
        zoom.lifetime = .keepAlways
        add(zoom)

        let ring = try Self.ringLumas(circle.image)
        let spread = (ring.max() ?? 0) - (ring.min() ?? 0)
        let mean = ring.reduce(0, +) / Double(max(ring.count, 1))
        let note = XCTAttachment(string: String(format: "frame %@\nring luma mean %.1f spread %.1f\n%@", "\(send.frame)",
                                                mean, spread, ring.map { String(format: "%.0f", $0) }.joined(separator: " ")))
        note.name = "\(look)-\(state)-ring"
        note.lifetime = .keepAlways
        add(note)
        XCTAssertLessThanOrEqual(spread, 10, "\(look) \(state): the send circle is one plain fill, not glass (ring \(ring))")
    }

    /// Rec. 709 lumas (0-255) at 16 points on a ring 62% and 80% of the way out from the circle's centre:
    /// past the arrow, inside the edge's anti-aliasing.
    private static func ringLumas(_ image: UIImage) throws -> [Double] {
        let cg = try XCTUnwrap(image.cgImage)
        let width = cg.width, height = cg.height
        var data = [UInt8](repeating: 0, count: width * height * 4)
        let space = CGColorSpaceCreateDeviceRGB()
        let drawn = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        XCTAssertTrue(drawn)
        let cx = Double(width) / 2, cy = Double(height) / 2
        let radius = Double(min(width, height)) / 2
        var values: [Double] = []
        for fraction in [0.62, 0.8] {
            for step in 0..<8 {
                let angle = Double(step) * .pi / 4 + .pi / 8
                let x = Int(cx + cos(angle) * radius * fraction), y = Int(cy + sin(angle) * radius * fraction)
                let i = (y * width + x) * 4
                let r = Double(data[i]), g = Double(data[i + 1]), b = Double(data[i + 2])
                values.append(0.2126 * r + 0.7152 * g + 0.0722 * b)
            }
        }
        return values
    }
}
