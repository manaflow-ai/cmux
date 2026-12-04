import UIKit
import XCTest

// THROWAWAY HARNESS (I33, never merged): TerminalKeyRowFadeUITests with classic's
// AccessoryEdgeFadeScrollView under the row (`-cmux-mobile-keybar-classic`).

/// Aziz, 2026-12-03: the key row needs the leading scroll fade classic cmux
/// iOS had (`AccessoryEdgeFadeScrollView`, #11271): "see how we implemented it
/// in cmux classic ios app cause it did it perfectly and apply it here."
///
/// The row is launched resting, scrolled 8 pt and scrolled 28 pt
/// (`-cmux-mobile-keybar-offset`, DEBUG). A thin column just inside the
/// scroller's leading edge, inside the first key, is read each time: at rest
/// it is the key's own glass (no fade), at 8 pt partly faded, past the 24 pt
/// band nearly the terminal's background. The pinned keys' last cap is read
/// too: nothing is drawn under it. Dark and light; each state attaches the row.
final class ClassicFadeHarnessUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    func testClassicFadeDark() throws {
        try check(look: "dark", appearance: .dark)
    }

    @MainActor
    func testClassicFadeLight() throws {
        try check(look: "light", appearance: .light)
    }

    private struct Reading {
        let edge: Double
        let pinned: Double
        let background: Double
    }

    @MainActor
    private func check(look: String, appearance: XCUIDevice.Appearance) throws {
        XCUIDevice.shared.appearance = appearance
        defer { XCUIDevice.shared.appearance = .dark }
        let rest = try reading(look: look, offset: nil, name: "rest")
        let partial = try reading(look: look, offset: 8, name: "scrolled-8")
        let full = try reading(look: look, offset: 28, name: "scrolled-28")
        let numbers = XCTAttachment(string: """
            \(look) edge luma: rest=\(rest.edge) scrolled8=\(partial.edge) scrolled28=\(full.edge) background=\(rest.background)
            \(look) pinned composer key luma: rest=\(rest.pinned) scrolled8=\(partial.pinned) scrolled28=\(full.pinned)
            """)
        numbers.name = "classic-\(look)-fade-numbers"
        numbers.lifetime = .keepAlways
        add(numbers)

        // At rest the first key is whole: its glass is well above the background.
        XCTAssertGreaterThan(rest.edge - rest.background, 8, "\(look): no fade at rest")
        // The fade ramps in: partly at 8 pt, nearly all the way past the band.
        XCTAssertLessThan(partial.edge, rest.edge - 1, "\(look): fades a little at 8 pt")
        XCTAssertGreaterThan(partial.edge, full.edge + 1, "\(look): fades more past the band")
        XCTAssertLessThan(full.edge - full.background, (rest.edge - rest.background) * 0.5,
                          "\(look): past the band the edge is close to the background")
        // Nothing under the pinned keys: their last cap reads the same whatever the scroll.
        XCTAssertEqual(partial.pinned, rest.pinned, accuracy: 3, "\(look): pinned key unchanged at 8 pt")
        XCTAssertEqual(full.pinned, rest.pinned, accuracy: 3, "\(look): pinned key unchanged at 28 pt")
    }

    @MainActor
    private func reading(look: String, offset: Int?, name: String) throws -> Reading {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-idle", "-cmux-mobile-keybar-classic"]
        if let offset { app.launchArguments += ["-cmux-mobile-keybar-offset", String(offset)] }
        app.launch()
        defer { app.terminate() }

        let composerKey = app.buttons["terminal.key.composer"]
        XCTAssertTrue(composerKey.waitForExistence(timeout: 30), "\(look) \(name): key row\n\(app.debugDescription)")
        // The offset is applied a second after the row appears; let it settle.
        Thread.sleep(forTimeInterval: 3)
        let shot = app.screenshot()
        let pinned = composerKey.frame
        let window = app.windows.firstMatch.frame
        let edge = pinned.maxX
        let band = CGRect(x: 0, y: pinned.minY - 10, width: window.width, height: pinned.height + 20)
        let row = XCTAttachment(image: try Self.crop(shot.image, to: band))
        row.name = "classic-\(look)-row-\(name)"
        row.lifetime = .keepAlways
        add(row)
        let zoom = XCTAttachment(image: try Self.crop(shot.image, to: CGRect(x: edge - 50, y: band.minY, width: 110, height: band.height)))
        zoom.name = "classic-\(look)-edge-\(name)"
        zoom.lifetime = .keepAlways
        add(zoom)
        let full = XCTAttachment(screenshot: shot)
        full.name = "classic-\(look)-screen-\(name)"
        full.lifetime = .keepAlways
        add(full)

        // Inside the first key (the scroller's 4 pt inset, then 1-3 pt in),
        // away from its glyph; the background just above the row.
        let middle = CGRect(x: 0, y: pinned.midY - 5, width: 0, height: 10)
        let edgeColumn = CGRect(x: edge + 5, y: middle.minY, width: 2, height: middle.height)
        let pinnedColumn = CGRect(x: pinned.maxX - 4, y: middle.minY, width: 2, height: middle.height)
        // The dock's backing, in the 6 pt gap after the pinned keyboard key.
        let keyboardKey = app.buttons["terminal.key.keyboard"].frame
        let background = CGRect(x: keyboardKey.maxX + 2, y: middle.minY, width: 2, height: middle.height)
        return Reading(edge: try Self.meanLuma(shot.image, in: edgeColumn),
                       pinned: try Self.meanLuma(shot.image, in: pinnedColumn),
                       background: try Self.meanLuma(shot.image, in: background))
    }

    private static func crop(_ image: UIImage, to rect: CGRect) throws -> UIImage {
        let cg = try XCTUnwrap(image.cgImage)
        let scale = CGFloat(cg.width) / image.size.width
        let pixels = CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale).integral
        return UIImage(cgImage: try XCTUnwrap(cg.cropping(to: pixels)), scale: image.scale, orientation: .up)
    }

    private static func meanLuma(_ image: UIImage, in rect: CGRect) throws -> Double {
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
        var sum = 0.0
        for index in stride(from: 0, to: data.count, by: 4) {
            sum += 0.2126 * Double(data[index]) + 0.7152 * Double(data[index + 1]) + 0.0722 * Double(data[index + 2])
        }
        return sum / Double(max(1, width * height))
    }
}
