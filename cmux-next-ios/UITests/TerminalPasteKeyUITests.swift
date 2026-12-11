import UIKit
import Vision
import XCTest

/// Aziz, 2026-12-03 and again 2026-12-04 on his phone: the key row's Paste key drew as a
/// solid black slab, taller than the other keys, over the row's glass.
///
/// Paste was a system `UIPasteControl`, which iOS draws itself: on a phone its clear background
/// came out opaque black, at no less than 41 x 34 pt. Paste is now a glyph key like Tab. Checks,
/// in dark and in light: it is exactly a glyph key's size, on the row's line, one gap from its
/// neighbours; its glyph draws on the same glass tone as Shift's; and a tap pastes the clipboard
/// into the terminal (the demo's shell echoes it, read back from the screen). iOS may ask "Allow
/// Paste" for a clipboard from another app (the test runner here); the test allows it and notes
/// that it asked. Each look attaches the row, the key, and the pasted screen.
final class TerminalPasteKeyUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    func testPasteKeyDark() throws {
        try check(look: "dark", appearance: .dark)
    }

    @MainActor
    func testPasteKeyLight() throws {
        try check(look: "light", appearance: .light)
    }

    /// What the test copies: one word the screen reader below can find.
    private static let marker = "PASTEKEYOK"

    @MainActor
    private func check(look: String, appearance: XCUIDevice.Appearance) throws {
        XCUIDevice.shared.appearance = appearance
        defer { XCUIDevice.shared.appearance = .dark }
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        // No scripted intro: the demo shell ignores input while it types its own commands.
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-idle",
                                "-cmux-mobile-term-no-intro"]
        // The clipboard holds text before the app starts, as after a copy in
        // another app: the control comes up enabled. (Written while the app
        // runs, it reaches the app only when the app next becomes active, so
        // the control would stay dimmed.)
        UIPasteboard.general.string = "echo \(Self.marker)"
        app.launchArguments += ZeroArm.arguments
        app.launch()
        defer { app.terminate() }

        let paste = app.buttons["terminal.key.paste"]
        let shift = app.buttons["terminal.key.shift"]
        let tab = app.buttons["terminal.key.tab"]
        XCTAssertTrue(paste.waitForExistence(timeout: 30), "\(look): Paste in the key row\n\(app.debugDescription)")
        XCTAssertTrue(shift.waitForExistence(timeout: 5), "\(look): Shift beside it")
        Thread.sleep(forTimeInterval: 2)

        // A glyph key's size, line and slot: Shift's size, one 4 pt gap after Shift, one before Tab.
        let key = paste.frame, neighbour = shift.frame, next = tab.frame
        let numbers = XCTAttachment(string: "\(look) paste=\(key) shift=\(neighbour) tab=\(next)")
        numbers.name = "\(look)-paste-frames"
        numbers.lifetime = .keepAlways
        add(numbers)
        XCTAssertEqual(key.width, neighbour.width, accuracy: 0.5, "\(look): Paste is a glyph key wide (\(key))")
        XCTAssertEqual(key.height, neighbour.height, accuracy: 0.5, "\(look): Paste is the row's height, not taller (\(key))")
        XCTAssertEqual(key.midY, neighbour.midY, accuracy: 0.5, "\(look): Paste sits on the row's line")
        XCTAssertEqual(key.minX - neighbour.maxX, 4, accuracy: 0.5, "\(look): Paste is one gap after Shift")
        XCTAssertEqual(next.minX - key.maxX, 4, accuracy: 0.5, "\(look): Tab is one gap after Paste")

        let before = app.screenshot()
        shoot(before, "\(look)-screen")
        shoot(try Self.crop(before.image, to: rowRect(app, around: key)), "\(look)-key-row")
        shoot(try Self.crop(before.image, to: key.insetBy(dx: -8, dy: -8)), "\(look)-paste-key")

        // Its glyph draws: the cap is not one flat colour.
        let spread = try Self.lumaSpread(before.image, in: key.insetBy(dx: key.width * 0.2, dy: key.height * 0.2))
        let shiftSpread = try Self.lumaSpread(before.image, in: neighbour.insetBy(dx: neighbour.width * 0.2, dy: neighbour.height * 0.2))
        // Not a slab: the same glass tone as Shift's and Tab's beside it.
        let pasteLuma = try Self.meanLuma(before.image, in: key.insetBy(dx: 2, dy: 2))
        let shiftLuma = try Self.meanLuma(before.image, in: neighbour.insetBy(dx: 2, dy: 2))
        let tabLuma = try Self.meanLuma(before.image, in: next.insetBy(dx: 2, dy: 2))
        let lumas = XCTAttachment(string: "\(look) mean luma paste=\(pasteLuma) shift=\(shiftLuma) tab=\(tabLuma); spread paste=\(spread) shift=\(shiftSpread)")
        lumas.name = "\(look)-paste-luma"
        lumas.lifetime = .keepAlways
        add(lumas)
        XCTAssertGreaterThan(spread, 40, "\(look): Paste draws its glyph at full strength (luma spread \(spread), Shift \(shiftSpread))")
        XCTAssertLessThan(abs(pasteLuma - shiftLuma), 20, "\(look): Paste's cap is the same glass tone as Shift's")
        XCTAssertLessThan(abs(pasteLuma - tabLuma), 20, "\(look): Paste's cap is the same glass tone as Tab's")

        // A tap pastes into the terminal. By coordinate: the key row's controls are drawn and take
        // real touches, while XCTest's isHittable reads them as covered on this page.
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: key.midX, dy: key.midY)).tap()
        Thread.sleep(forTimeInterval: 0.5)
        shoot(XCUIScreen.main.screenshot(), "\(look)-after-tap")
        // iOS asks before an app reads a clipboard another app wrote: allow it, and say it asked.
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        var asked = "no prompt"
        for host in [springboard, app] {
            let allow = host.buttons["Allow Paste"]
            if allow.waitForExistence(timeout: host == springboard ? 5 : 2) {
                shoot(XCUIScreen.main.screenshot(), "\(look)-paste-prompt")
                allow.tap()
                asked = "iOS asked Allow Paste (\(host == springboard ? "springboard" : "app")); allowed"
                break
            }
        }
        let prompt = XCTAttachment(string: "\(look): \(asked)")
        prompt.name = "\(look)-paste-prompt-note"
        prompt.lifetime = .keepAlways
        add(prompt)
        Thread.sleep(forTimeInterval: 2)
        let after = app.screenshot()
        shoot(after, "\(look)-pasted")
        let lines = try Self.text(in: after.image)
        let read = XCTAttachment(string: lines.joined(separator: "\n"))
        read.name = "\(look)-screen-text"
        read.lifetime = .keepAlways
        add(read)
        XCTAssertTrue(lines.contains { $0.uppercased().contains(Self.marker) },
                      "\(look): the pasted text reaches the terminal; on screen: \(lines)")
    }

    /// The whole row's band around the key, the screen's full width.
    @MainActor
    private func rowRect(_ app: XCUIApplication, around key: CGRect) -> CGRect {
        let width = app.windows.firstMatch.frame.width
        return CGRect(x: 0, y: key.minY - 14, width: width, height: key.height + 28)
    }

    @MainActor
    private func shoot(_ screenshot: XCUIScreenshot, _ name: String) {
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func shoot(_ image: UIImage, _ name: String) {
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private static func crop(_ image: UIImage, to rect: CGRect) throws -> UIImage {
        let cg = try XCTUnwrap(image.cgImage)
        let scale = CGFloat(cg.width) / image.size.width
        let pixels = CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale).integral
        return UIImage(cgImage: try XCTUnwrap(cg.cropping(to: pixels)), scale: image.scale, orientation: .up)
    }

    /// Text on screen, one string per line Vision reads.
    private static func text(in image: UIImage) throws -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: try XCTUnwrap(image.cgImage)).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
    }

    /// Rec. 709 lumas (0-255) of `rect` (points) in a screenshot.
    private static func lumas(_ image: UIImage, in rect: CGRect) throws -> [Double] {
        let crop = try XCTUnwrap(try Self.crop(image, to: rect).cgImage)
        let width = crop.width, height = crop.height
        var data = [UInt8](repeating: 0, count: width * height * 4)
        let space = CGColorSpaceCreateDeviceRGB()
        let drawn = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        XCTAssertTrue(drawn)
        // Typed parts: the one-expression sum took the Linux type checker past its limit.
        return stride(from: 0, to: data.count, by: 4).map { i -> Double in
            let r = Double(data[i]), g = Double(data[i + 1]), b = Double(data[i + 2])
            return 0.2126 * r + 0.7152 * g + 0.0722 * b
        }
    }

    private static func lumaSpread(_ image: UIImage, in rect: CGRect) throws -> Double {
        let values = try lumas(image, in: rect)
        return (values.max() ?? 0) - (values.min() ?? 0)
    }

    private static func meanLuma(_ image: UIImage, in rect: CGRect) throws -> Double {
        let values = try lumas(image, in: rect)
        return values.reduce(0, +) / Double(max(values.count, 1))
    }
}
