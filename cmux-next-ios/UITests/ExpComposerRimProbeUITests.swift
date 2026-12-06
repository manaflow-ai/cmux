import UIKit
import XCTest

/// EXPERIMENT ONLY (not for the PR): the terminal composer's rim and fill lumas per glass variant
/// (`-cmuxExpGlass N`), height, keyboard and appearance.
final class ExpComposerRimProbeUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    @MainActor func testV0() throws { try run(0) }
    @MainActor func testV1() throws { try run(1) }
    @MainActor func testV2() throws { try run(2) }
    @MainActor func testV3() throws { try run(3) }
    @MainActor func testV4() throws { try run(4) }
    @MainActor func testV6() throws { try run(6) }

    private var lines: [String] = []

    @MainActor
    private func run(_ variant: Int) throws {
        for (look, appearance) in [("dark", XCUIDevice.Appearance.dark), ("light", .light)] {
            XCUIDevice.shared.appearance = appearance
            try walk(variant: variant, look: look)
        }
        XCUIDevice.shared.appearance = .dark
        let note = XCTAttachment(string: lines.joined(separator: "\n"))
        note.name = "v\(variant)-numbers"
        note.lifetime = .keepAlways
        add(note)
        print(lines.joined(separator: "\n"))
    }

    @MainActor
    private func walk(variant: Int, look: String) throws {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-idle",
                                "-cmuxExpGlass", String(variant)]
        app.launch()
        defer { app.terminate() }
        let field = app.textViews["terminal.composer.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 30))
        Thread.sleep(forTimeInterval: 2)
        measure(app, "v\(variant)-\(look)-empty-kbddown")
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        field.typeText("one")
        Thread.sleep(forTimeInterval: 1.5)
        measure(app, "v\(variant)-\(look)-1line-kbdup")
        field.typeText("\ntwo\nthree")
        Thread.sleep(forTimeInterval: 1.5)
        measure(app, "v\(variant)-\(look)-3lines-kbdup")
        field.typeText((4...16).map { "\nline \($0)" }.joined())
        Thread.sleep(forTimeInterval: 1.5)
        measure(app, "v\(variant)-\(look)-max-kbdup")
        field.swipeDown(velocity: .slow)
        measure(app, "v\(variant)-\(look)-max-scrolled-now")
        Thread.sleep(forTimeInterval: 2.5)
        measure(app, "v\(variant)-\(look)-max-scrolled-settled")
        for _ in 0..<3 where app.keyboards.firstMatch.exists {
            app.descendants(matching: .any)["terminal.key.keyboard"].firstMatch.tap()
            _ = app.keyboards.firstMatch.waitForNonExistence(timeout: 3)
        }
        Thread.sleep(forTimeInterval: 1.5)
        measure(app, "v\(variant)-\(look)-max-kbddown")
    }

    @MainActor
    private func measure(_ app: XCUIApplication, _ name: String) {
        let field = app.textViews["terminal.composer.field"].firstMatch
        let send = app.buttons["terminal.composer.send"].firstMatch
        let attach = app.buttons["terminal.composer.attach"].firstMatch
        let shot = app.screenshot()
        guard let cg = shot.image.cgImage else { return }
        let scale = CGFloat(cg.width) / app.windows.firstMatch.frame.width
        let px = Pixels(cg)
        let f = field.frame, s = send.frame
        // The field's glass: 14 pt before the text view, 6 pt after the send circle, the text view's height.
        let box = CGRect(x: f.minX - 14, y: f.minY, width: s.maxX + 6 - (f.minX - 14), height: f.height)
        func profileX(_ x0: CGFloat, _ y: CGFloat) -> (bg: Double, peak: Double, inside: Double) {
            let bg = px.luma(Int((x0 - 5) * scale), Int(y * scale))
            var peak = 0.0
            for dx in stride(from: -2.0, through: 3.0, by: 1.0 / scale) { peak = max(peak, px.luma(Int((x0 + dx) * scale), Int(y * scale))) }
            let inside = px.luma(Int((x0 + 8) * scale), Int(y * scale))
            return (bg, peak, inside)
        }
        func profileY(_ x: CGFloat, _ y0: CGFloat) -> (bg: Double, peak: Double, inside: Double) {
            let bg = px.luma(Int(x * scale), Int((y0 - 5) * scale))
            var peak = 0.0
            for dy in stride(from: -2.0, through: 3.0, by: 1.0 / scale) { peak = max(peak, px.luma(Int(x * scale), Int((y0 + dy) * scale))) }
            let inside = px.luma(Int(x * scale), Int((y0 + 6) * scale))
            return (bg, peak, inside)
        }
        let left = profileX(box.minX, box.midY)
        let top = profileY(box.midX, box.minY)
        let a = attach.exists ? profileX(attach.frame.minX, attach.frame.midY) : (bg: 0, peak: 0, inside: 0)
        let line = String(format: "%@ h=%.0f left bg=%.0f rim=%.0f in=%.0f | top bg=%.0f rim=%.0f in=%.0f | attach bg=%.0f rim=%.0f in=%.0f",
                          name, box.height, left.bg, left.peak, left.inside, top.bg, top.peak, top.inside, a.bg, a.peak, a.inside)
        lines.append(line)
        let crop = box.insetBy(dx: -60, dy: -16).intersection(app.windows.firstMatch.frame)
        if let cut = cg.cropping(to: CGRect(x: crop.minX * scale, y: crop.minY * scale, width: crop.width * scale, height: crop.height * scale)) {
            let att = XCTAttachment(image: UIImage(cgImage: cut))
            att.name = name
            att.lifetime = .keepAlways
            add(att)
        }
        let full = XCTAttachment(screenshot: shot)
        full.name = name + "-screen"
        full.lifetime = .keepAlways
        add(full)
    }

    private struct Pixels {
        let data: [UInt8]
        let width: Int
        let height: Int
        init(_ cg: CGImage) {
            width = cg.width; height = cg.height
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            let w = width, h = height
            bytes.withUnsafeMutableBytes { buffer in
                let ctx = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                ctx?.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            data = bytes
        }
        func luma(_ x: Int, _ y: Int) -> Double {
            guard x >= 0, y >= 0, x < width, y < height else { return -1 }
            let i = (y * width + x) * 4
            return 0.2126 * Double(data[i]) + 0.7152 * Double(data[i + 1]) + 0.0722 * Double(data[i + 2])
        }
    }
}
