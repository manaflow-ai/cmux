import XCTest

/// Aziz, 2026-12-03, on the terminal composer's send button (17 Pro Max, dark): "It seems like the send
/// button with an arrow here is liquid glass itself. The white send button should not be liquid glass,
/// just a normal material."
///
/// And, 2026-12-04: "the send button's loading state should also use a native spinner".
///
/// The send circle is one plain fill: a ring of points between the glyph and the circle's edge has a
/// single tone (Liquid Glass draws a lit rim and refracts what is under it, so its ring varies). Shoots
/// the dock and the send circle, zoomed, in dark and light: keyboard down and empty, keyboard up with a
/// draft, keyboard down with the draft kept, after the send; and a send with attachments, frame by
/// frame while it uploads (the system spinner on the same circle, which never changes size).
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
    func testSendingDark() throws {
        try sending(look: "dark", appearance: .dark)
    }

    @MainActor
    func testSendingLight() throws {
        try sending(look: "light", appearance: .light)
    }

    /// A draft with two photos and a file uploading over the demo's slow link (they upload as they
    /// are attached, ChatGPT's composer): the button is busy and disabled through the uploads, then
    /// Send, then sent; the same circle in the same place throughout.
    @MainActor
    private func sending(look: String, appearance: XCUIDevice.Appearance) throws {
        XCUIDevice.shared.appearance = appearance
        defer { XCUIDevice.shared.appearance = .dark }
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_DEMO_COMPOSER"] = "sending"
        app.launchEnvironment["CMUX_MOBILE_DEMO_UPLOAD_BPS"] = "1536"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-composer"]
        app.launch()
        defer { app.terminate() }

        let send = app.buttons["terminal.composer.send"]
        XCTAssertTrue(send.waitForExistence(timeout: 30), "\(look): the send button\n\(app.debugDescription)")
        XCTAssertTrue(app.descendants(matching: .any)["terminal.attachment"].firstMatch.waitForExistence(timeout: 10),
                      "\(look): the demo's attachments")
        let idle = send.frame
        var frames: [String] = []
        var sawUploading = false
        for index in 1...40 {
            // One read of the element per frame: label and frame from the same snapshot.
            guard send.waitForExistence(timeout: 2) else {
                frames.append("\(index) (no send button)")
                XCTFail("\(look) frame \(index): the send button left the dock")
                continue
            }
            let label = send.label, frame = send.frame
            let busy = label == "Uploading attachments"
            if busy { sawUploading = true; XCTAssertFalse(send.isEnabled, "\(look) frame \(index): Send waits for the uploads") }
            frames.append("\(index) \(label) \(frame)")
            XCTAssertEqual(frame.size.width, idle.size.width, accuracy: 0.5, "\(look) frame \(index): the circle keeps its width")
            XCTAssertEqual(frame.size.height, idle.size.height, accuracy: 0.5, "\(look) frame \(index): the circle keeps its height")
            XCTAssertEqual(frame.midX, idle.midX, accuracy: 0.5, "\(look) frame \(index): the circle stays in place")
            try record(app, send, look: look, state: "sending-\(index)-\(busy ? "busy" : "ready")", strict: busy)
            if !busy { break }
            Thread.sleep(forTimeInterval: 0.4)
        }
        let list = XCTAttachment(string: frames.joined(separator: "\n"))
        list.name = "\(look)-sending-frames"
        list.lifetime = .keepAlways
        add(list)
        XCTAssertTrue(sawUploading, "\(look): the button showed its uploading state: \(frames)")
        XCTAssertTrue(send.isEnabled, "\(look): every upload landed, Send goes")
        send.tap()
        XCTAssertTrue(app.descendants(matching: .any)["terminal.attachment"].firstMatch.waitForNonExistence(timeout: 15),
                      "\(look): the attachments went with the send")
        Thread.sleep(forTimeInterval: 0.5)
        try record(app, send, look: look, state: "sending-sent", strict: false)
        XCTAssertEqual(send.frame.size.width, idle.size.width, accuracy: 0.5, "\(look): sent, the circle keeps its size")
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
        XCTAssertTrue(field.waitForExistence(timeout: 30), "\(look): the composer field\n\(app.debugDescription)")
        XCTAssertTrue(send.waitForExistence(timeout: 10), "\(look): the send button")
        Thread.sleep(forTimeInterval: 1.5)
        try record(app, send, look: look, state: "kbd-down-empty", strict: false)

        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "\(look): the keyboard comes up")
        field.typeText("echo hi")
        Thread.sleep(forTimeInterval: 1)
        try record(app, send, look: look, state: "kbd-up-typed", strict: true)

        // The key row's keyboard key puts the keyboard down; the draft stays.
        for _ in 0..<3 where app.keyboards.firstMatch.exists {
            app.descendants(matching: .any)["terminal.key.keyboard"].firstMatch.tap()
            _ = app.keyboards.firstMatch.waitForNonExistence(timeout: 3)
        }
        XCTAssertFalse(app.keyboards.firstMatch.exists, "\(look): the keyboard goes down\n\(app.debugDescription)")
        Thread.sleep(forTimeInterval: 1)
        try record(app, send, look: look, state: "kbd-down-typed", strict: true)

        send.tap()
        Thread.sleep(forTimeInterval: 1)
        try record(app, send, look: look, state: "sent", strict: false)
    }

    /// The screen, the send circle zoomed and its ring's tones. `strict` (a filled circle: a draft, or
    /// sending): fails when the ring is not one tone. The empty circle's fill is translucent over the
    /// field's glass, so its ring is only recorded.
    @MainActor
    private func record(_ app: XCUIApplication, _ send: XCUIElement, look: String, state: String, strict: Bool) throws {
        let screen = app.screenshot()
        let shot = XCTAttachment(screenshot: screen)
        shot.name = "\(look)-\(state)"
        shot.lifetime = .keepAlways
        add(shot)
        guard send.exists else {
            XCTFail("\(look) \(state): no send button")
            return
        }
        // The circle is cut from the same screenshot as the screen, at the frame read right after it:
        // `send.screenshot()` is a second capture, and when an upload finished between the two (the
        // label goes "Uploading attachments" to "Send") it came back as the whole screen, so the ring
        // read the terminal behind it (testSendingDark, 2026-12-15).
        let frame = send.frame
        let circle = try Self.crop(screen.image, to: frame)
        let zoom = XCTAttachment(image: circle)
        zoom.name = "\(look)-\(state)-send"
        zoom.lifetime = .keepAlways
        add(zoom)

        let ring = try Self.ringLumas(circle)
        let spread = (ring.max() ?? 0) - (ring.min() ?? 0)
        let mean = ring.reduce(0, +) / Double(max(ring.count, 1))
        let note = XCTAttachment(string: String(format: "frame %@\nring luma mean %.1f spread %.1f\n%@", "\(frame)",
                                                mean, spread, ring.map { String(format: "%.0f", $0) }.joined(separator: " ")))
        note.name = "\(look)-\(state)-ring"
        note.lifetime = .keepAlways
        add(note)
        if strict {
            XCTAssertLessThanOrEqual(spread, 10, "\(look) \(state): the send circle is one plain fill, not glass (ring \(ring))")
        }
    }

    /// The part of a screenshot under `frame` (points), at the screenshot's own scale.
    private static func crop(_ image: UIImage, to frame: CGRect) throws -> UIImage {
        let cg = try XCTUnwrap(image.cgImage)
        let scale = CGFloat(cg.width) / image.size.width
        let pixels = CGRect(x: frame.minX * scale, y: frame.minY * scale, width: frame.width * scale, height: frame.height * scale)
            .integral.intersection(CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        let cut = try XCTUnwrap(cg.cropping(to: pixels), "the send circle's frame \(frame) is on the screen")
        return UIImage(cgImage: cut, scale: scale, orientation: .up)
    }

    /// Rec. 709 lumas (0-255) at 16 points on rings 80% and 88% of the way out from the circle's centre:
    /// past the arrow and the spinner's spokes, inside the edge's anti-aliasing.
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
        for fraction in [0.8, 0.88] {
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
