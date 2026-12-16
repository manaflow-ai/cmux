import XCTest

/// Aziz, 2026-12-03, on the terminal composer's send button (17 Pro Max, dark): "It seems like the send
/// button with an arrow here is liquid glass itself. The white send button should not be liquid glass,
/// just a normal material."
///
/// And, 2026-12-15, on a terminal draft with a video uploading: "it's correct that i shouldn't be able to
/// send while there is media being uploaded, but i prefer that instead of a spinner a disabled state ui is
/// used for the send button." (That replaced the 2026-12-04 spinner.)
///
/// The send circle is one plain fill: a ring of points between the glyph and the circle's edge has a
/// single tone (Liquid Glass draws a lit rim and refracts what is under it, so its ring varies). Shoots
/// the dock and the send circle, zoomed, in dark and light: keyboard down and empty, keyboard up with a
/// draft, keyboard down with the draft kept, after the send; and a send with attachments, frame by
/// frame while they upload (the up-arrow in the disabled look of an empty draft, no spinner, on the
/// same circle, which never changes size).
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

    /// A draft with two photos and a file uploading over the demo's link, each held halfway until the
    /// test lets it land (`CMUX_MOBILE_DEMO_UPLOAD_HOLD`), so the frames are read while the uploads
    /// surely run however long the launch took: the button is the arrow in the disabled look and off
    /// through the uploads, then Send, then sent; the same circle in the same place throughout.
    @MainActor
    private func sending(look: String, appearance: XCUIDevice.Appearance) throws {
        XCUIDevice.shared.appearance = appearance
        defer { XCUIDevice.shared.appearance = .dark }
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_DEMO_COMPOSER"] = "sending"
        app.launchEnvironment["CMUX_MOBILE_DEMO_UPLOAD_BPS"] = String(256 << 10)
        app.launchEnvironment["CMUX_MOBILE_DEMO_UPLOAD_HOLD"] = "1"
        // The terminal page takes its Mac's theme's look, not the phone's: light is a light theme.
        if appearance == .light { app.launchEnvironment["CMUX_MOBILE_DEMO_TERMINAL_THEME"] = "light" }
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-composer"]
        app.launch()
        defer { app.terminate() }

        let send = app.buttons["terminal.composer.send"]
        XCTAssertTrue(send.waitForExistence(timeout: 30), "\(look): the send button\n\(app.debugDescription)")
        XCTAssertTrue(app.descendants(matching: .any)["terminal.attachment"].firstMatch.waitForExistence(timeout: 10),
                      "\(look): the demo's attachments")
        let waiting = NSPredicate(format: "value == 'Waiting for attachments to upload'")
        expectation(for: waiting, evaluatedWith: send)
        waitForExpectations(timeout: 10)
        let idle = send.frame
        var frames: [String] = []
        var held: [Circle] = []
        // Held: every frame is the waiting button. One snapshot per frame: label, value, enabled and
        // frame from the same read.
        for index in 1...4 {
            let now = try send.snapshot()
            frames.append("\(index) \(now.label) [\(now.value as? String ?? "")] enabled=\(now.isEnabled) \(now.frame)")
            XCTAssertEqual(now.label, "Send", "\(look) frame \(index): the button is Send, not a progress label")
            XCTAssertEqual(now.value as? String, "Waiting for attachments to upload", "\(look) frame \(index): it says why it waits")
            XCTAssertFalse(now.isEnabled, "\(look) frame \(index): Send waits for the uploads")
            XCTAssertEqual(now.frame.size.width, idle.size.width, accuracy: 0.5, "\(look) frame \(index): the circle keeps its width")
            XCTAssertEqual(now.frame.size.height, idle.size.height, accuracy: 0.5, "\(look) frame \(index): the circle keeps its height")
            XCTAssertEqual(now.frame.midX, idle.midX, accuracy: 0.5, "\(look) frame \(index): the circle stays in place")
            held.append(try record(app, send, look: look, state: "sending-\(index)-waiting", strict: false))
            Thread.sleep(forTimeInterval: 0.4)
        }
        // Let the uploads land: Send lights up in the same circle.
        Self.releaseUploads()
        let released = Date()
        expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: send)
        waitForExpectations(timeout: 30)
        frames.append("released, enabled after \(String(format: "%.1f", Date().timeIntervalSince(released))) s")
        Thread.sleep(forTimeInterval: 0.6)
        let now = try send.snapshot()
        frames.append("ready \(now.label) [\(now.value as? String ?? "")] enabled=\(now.isEnabled) \(now.frame)")
        XCTAssertEqual(now.label, "Send")
        XCTAssertEqual(now.value as? String ?? "", "", "\(look): landed, nothing to wait for")
        XCTAssertEqual(now.frame.size.width, idle.size.width, accuracy: 0.5, "\(look): ready, the circle keeps its size")
        XCTAssertEqual(now.frame.midX, idle.midX, accuracy: 0.5, "\(look): ready, the circle stays in place")
        let ready = try record(app, send, look: look, state: "sending-ready", strict: true)
        send.tap()
        XCTAssertTrue(app.descendants(matching: .any)["terminal.attachment"].firstMatch.waitForNonExistence(timeout: 15),
                      "\(look): the attachments went with the send")
        Thread.sleep(forTimeInterval: 0.5)
        let empty = try record(app, send, look: look, state: "sending-sent", strict: false)
        XCTAssertEqual(send.frame.size.width, idle.size.width, accuracy: 0.5, "\(look): sent, the circle keeps its size")

        // The waiting circle is the empty draft's disabled one (its plain fill), not the ready fill,
        // and it holds the arrow's stem at its centre, where a spinner is hollow.
        for (index, circle) in held.enumerated() {
            frames.append(String(format: "waiting %d ring %.1f centre ink %.1f; ready ring %.1f; empty ring %.1f",
                                 index + 1, circle.ring, circle.centreInk, ready.ring, empty.ring))
            XCTAssertEqual(circle.ring, empty.ring, accuracy: 14, "\(look) frame \(index + 1): the disabled fill an empty draft has")
            XCTAssertGreaterThan(abs(circle.ring - ready.ring), 40, "\(look) frame \(index + 1): not the ready fill")
            XCTAssertGreaterThan(circle.centreInk, 18, "\(look) frame \(index + 1): the arrow at the centre, not a spinner")
        }
        XCTAssertGreaterThan(ready.centreInk, 18, "\(look): the ready arrow at the centre")
        let list = XCTAttachment(string: frames.joined(separator: "\n"))
        list.name = "\(look)-sending-frames"
        list.lifetime = .keepAlways
        add(list)
    }

    /// Lets the demo's held uploads land: the Darwin notification `DemoUploadHold.releaseName`
    /// (CmuxMobileTransport), which reaches the app from the test runner. The name is spelled out
    /// here (the UI test target does not link the kit): keep it the same as `releaseName`.
    static func releaseUploads() {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName("dev.cmux.mobile.demo.upload.release" as CFString), nil, nil, true)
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

    /// What a recorded circle reads: its ring's mean luma, and how far the centre's ink is from it.
    struct Circle { var ring: Double; var centreInk: Double }

    /// The screen, the send circle zoomed and its ring's tones. `strict` (a filled circle: a draft, or
    /// sending): fails when the ring is not one tone. The empty circle's fill is translucent over the
    /// field's glass, so its ring is only recorded.
    @MainActor @discardableResult
    private func record(_ app: XCUIApplication, _ send: XCUIElement, look: String, state: String, strict: Bool) throws -> Circle {
        let screen = app.screenshot()
        let shot = XCTAttachment(screenshot: screen)
        shot.name = "\(look)-\(state)"
        shot.lifetime = .keepAlways
        add(shot)
        guard send.exists else {
            XCTFail("\(look) \(state): no send button")
            return Circle(ring: 0, centreInk: 0)
        }
        // The circle is cut from the same screenshot as the screen, at the frame read right after it:
        // `send.screenshot()` is a second capture, and when an upload finished between the two (the
        // button lit up) it came back as the whole screen, so the ring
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
        let ink = try Self.centreInk(circle, ringMean: mean)
        let note = XCTAttachment(string: String(format: "frame %@\nring luma mean %.1f spread %.1f centre ink %.1f\n%@", "\(frame)",
                                                mean, spread, ink, ring.map { String(format: "%.0f", $0) }.joined(separator: " ")))
        note.name = "\(look)-\(state)-ring"
        note.lifetime = .keepAlways
        add(note)
        if strict {
            XCTAssertLessThanOrEqual(spread, 10, "\(look) \(state): the send circle is one plain fill, not glass (ring \(ring))")
        }
        return Circle(ring: mean, centreInk: ink)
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

    /// How far the ink on the circle's centre line (the middle 16% of its height) gets from the ring's
    /// tone: the up-arrow's stem runs through the centre, a spinner's spokes leave it empty.
    private static func centreInk(_ image: UIImage, ringMean: Double) throws -> Double {
        let (width, height, luma) = try lumas(image)
        var most = 0.0
        for y in Int(Double(height) * 0.42)...Int(Double(height) * 0.58) {
            for x in (width / 2 - 1)...(width / 2 + 1) { most = max(most, abs(luma(x, y) - ringMean)) }
        }
        return most
    }

    /// Rec. 709 lumas (0-255) at 16 points on rings 80% and 88% of the way out from the circle's centre:
    /// past the arrow, inside the edge's anti-aliasing.
    private static func ringLumas(_ image: UIImage) throws -> [Double] {
        let (width, height, luma) = try lumas(image)
        let cx = Double(width) / 2, cy = Double(height) / 2
        let radius = Double(min(width, height)) / 2
        var values: [Double] = []
        for fraction in [0.8, 0.88] {
            for step in 0..<8 {
                let angle = Double(step) * .pi / 4 + .pi / 8
                values.append(luma(Int(cx + cos(angle) * radius * fraction), Int(cy + sin(angle) * radius * fraction)))
            }
        }
        return values
    }

    /// The image's size in pixels and its Rec. 709 luma (0-255) at a pixel.
    private static func lumas(_ image: UIImage) throws -> (Int, Int, (Int, Int) -> Double) {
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
        let pixels = data
        return (width, height, { x, y in
            let i = (min(max(y, 0), height - 1) * width + min(max(x, 0), width - 1)) * 4
            return 0.2126 * Double(pixels[i]) + 0.7152 * Double(pixels[i + 1]) + 0.0722 * Double(pixels[i + 2])
        })
    }
}
