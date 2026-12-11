import ImageIO
import UIKit
import XCTest

/// A glass circle that opens a menu closes back into its circle. Aziz, 2026-12-04, on his phone:
/// "on chief, theres a brief moment where top right more button becomes a square as it morphs back
/// from becoming a menu." Chief's header "…" is a button over a glass circle, round only by
/// `layer.cornerRadius`. iOS 26 morphs the menu's glass out of the button and back into it, shaped
/// by `cornerConfiguration` (square by default), so it closed into a 44 pt square until the morph ended.
///
/// Opens and closes Chief's "…" menu five times, light and dark, for the step's 60 fps `video`:
/// each close is marked (`NAVT flow=glassmenu-NAME-ROUND event=stimulus|end t=<epoch>`, in a text
/// attachment) so it can be cut from ui-video.mp4 (ui-video-start.txt) and read frame by frame.
///
///     cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA \
///       --arg test --arg ui=GlassMenuCloseShapeUITests --arg video --artifact artifacts/ios-sim/evidence.zip
final class GlassMenuCloseShapeUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    // MARK: Chief's header "…" (the report)

    @MainActor func testChiefMoreClosesIntoItsCircleLight() { chiefMore(appearance: "light") }
    @MainActor func testChiefMoreClosesIntoItsCircleDark() { chiefMore(appearance: "dark") }

    // The app's other glass controls that open a menu were read frame by frame on the base build
    // (2026-12-04, iPhone 16e): the team drawer's (+), the tab grid's More and New Task's attach (+, since removed),
    // SwiftUI Menus on glass, morph back into their circles; the current tab's chip keeps its capsule.
    // Only Chief's header, a UIKit button in a glass circle, closed into a square.

    @MainActor
    private func chiefMore(appearance: String) {
        let app = launch(appearance: appearance, ["-cmux-mobile-demo", "chief-open"])
        XCTAssertTrue(app.textViews["conversation.composer.text"].waitForExistence(timeout: 30), "Chief's composer\n\(app.debugDescription)")
        let more = app.buttons["conversation.header.trailing"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 10), "Chief's header More\n\(app.debugDescription)")
        // The transcript's lower left, clear of the menu hanging from the top right (the menu takes
        // the tap that closes it).
        let outside = app.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.7))
        for round in 1...5 {
            cycle(app, more, item: "Invite to cmux", outside: outside, name: "chief-\(appearance)", round: round)
        }
        app.terminate()
    }

    // MARK: One open and close

    /// Opens `button`'s menu (it shows `item`), closes it with a tap at `outside` (a point outside
    /// the open menu) and waits for it to go. The close is read from the step's 60 fps video, frame
    /// by frame: XCUITest's tap returns only once the app is idle, after the morph, so no screenshot
    /// taken here can see it (the kit test `headerMenuOpensAndClosesThroughTheGlassCircle` is the
    /// gate). The close's epoch times go in a text attachment, `glassmenu-NAME-ROUND`, to find it in
    /// the video (`ui-video-start.txt`): a UI test's own output reaches no file of the fleet step.
    @MainActor
    private func cycle(_ app: XCUIApplication, _ button: XCUIElement, item: String, outside: XCUICoordinate,
                       name: String, round: Int) {
        pause(0.8)
        let frame = button.frame
        let flow = "glassmenu-\(name)-\(round)"
        var lines = ["GLASSMENU \(name) frame=\(frame) screen=\(app.frame.size)"]
        let rest = XCUIScreen.main.screenshot()
        if let pixels = Shot(rest, screenWidth: app.frame.width)?.pixels {
            // The appearance the screen is really in: a light capture is never labeled dark.
            lines.append("rest luma=\(Int(Self.luma(pixels, around: frame) ?? -1))")
        }
        if round == 1 { attach(rest.image, "\(name)-rest") }
        button.tap()
        guard waitFor(5, { Self.menuShows(app, item) }) else {
            attachText(lines.joined(separator: "\n"), flow)
            return XCTFail("\(name) round \(round): the menu (\(item)) did not open\n\(app.debugDescription)")
        }
        pause(0.8)
        if round == 1 { attach(XCUIScreen.main.screenshot().image, "\(name)-open") }
        lines.append(mark(flow, "stimulus"))
        outside.tap()
        let closed = waitFor(5, { !Self.menuShows(app, item) })
        lines.append(mark(flow, "end"))
        attachText(lines.joined(separator: "\n"), flow)
        if round == 1 { attach(XCUIScreen.main.screenshot().image, "\(name)-closed") }
        XCTAssertTrue(closed, "\(name) round \(round): the menu closes")
        XCTAssertTrue(button.isHittable, "\(name) round \(round): the button is back")
    }

    // MARK: Reading the button's shape

    /// The mean brightness (0-255) just outside `frame`: which appearance the screen is really in.
    static func luma(_ p: Pixels, around f: CGRect) -> Double? {
        guard let c = p.mean(x: f.minX - 8, y: f.midY) else { return nil }
        return 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2]
    }

    /// One screenshot: its image (for attachments) and its pixels.
    struct Shot {
        let image: UIImage
        let pixels: Pixels

        /// The screenshot's pixels in the app's points: `screenWidth` is the screen's width in
        /// points (the image's own size and scale are not relied on). Its PNG, through ImageIO,
        /// when its image has no CGImage.
        init?(_ screenshot: XCUIScreenshot, screenWidth: CGFloat) {
            let image = screenshot.image
            self.image = image
            let cg = image.cgImage ?? {
                guard let source = CGImageSourceCreateWithData(screenshot.pngRepresentation as CFData, nil) else { return nil }
                return CGImageSourceCreateImageAtIndex(source, 0, nil)
            }()
            guard let cg, let pixels = Pixels(cg, screenWidth: screenWidth) else { return nil }
            self.pixels = pixels
        }
    }

    /// A screenshot's RGBA bytes, read in points.
    struct Pixels {
        let bytes: [UInt8]
        let width: Int
        let height: Int
        let scale: CGFloat
        var widthPoints: CGFloat { CGFloat(width) / scale }

        init?(_ cg: CGImage, screenWidth: CGFloat) {
            guard screenWidth > 0 else { return nil }
            width = cg.width
            height = cg.height
            scale = CGFloat(cg.width) / screenWidth
            var buffer = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
            let drawn: Bool = buffer.withUnsafeMutableBytes { raw in
                guard let context = CGContext(data: raw.baseAddress, width: cg.width, height: cg.height, bitsPerComponent: 8,
                                              bytesPerRow: cg.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
                return true
            }
            guard drawn else { return nil }
            bytes = buffer
        }

        /// The mean RGB of the 2 x 2 pt patch centered on (x, y) points (y from the top).
        func mean(x: CGFloat, y: CGFloat) -> [Double]? {
            let x0 = Int(((x - 1) * scale).rounded()), y0 = Int(((y - 1) * scale).rounded())
            let side = max(1, Int((2 * scale).rounded()))
            guard x0 >= 0, y0 >= 0, x0 + side <= width, y0 + side <= height else { return nil }
            var sum = [0.0, 0.0, 0.0]
            for py in y0..<(y0 + side) {
                for px in x0..<(x0 + side) {
                    let i = (py * width + px) * 4
                    for c in 0..<3 { sum[c] += Double(bytes[i + c]) }
                }
            }
            let n = Double(side * side)
            return sum.map { $0 / n }
        }
    }

    // MARK: Helpers

    /// Whether a row of the open menu, labeled `item`, is on screen (sized: the app keeps hidden,
    /// zero-size elements with some of these labels, such as its Command Palette key).
    @MainActor
    static func menuShows(_ app: XCUIApplication, _ item: String) -> Bool {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", item)).allElementsBoundByIndex
            .contains { $0.exists && $0.frame.width > 40 && $0.frame.height > 20 }
    }

    @MainActor
    private func waitFor(_ seconds: TimeInterval, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        repeat {
            if condition() { return true }
            pause(0.2)
        } while Date() < end
        return false
    }

    @MainActor
    private func launch(appearance: String, _ arguments: [String]) -> XCUIApplication {
        launch(XCUIApplication(), appearance: appearance, arguments)
    }

    @MainActor
    private func launch(_ app: XCUIApplication, appearance: String, _ arguments: [String]) -> XCUIApplication {
        XCUIDevice.shared.appearance = appearance == "dark" ? .dark : .light
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", appearance,
                                "-AppleInterfaceStyle", appearance == "dark" ? "Dark" : "Light"] + arguments
        app.launchArguments += ZeroArm.arguments
        app.launch()
        return app
    }

    private func attach(_ image: UIImage, _ name: String) {
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func attachText(_ text: String, _ name: String) {
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// A `NAVT` mark (the epoch time of `event`), printed and returned for the cycle's attachment.
    private func mark(_ flow: String, _ event: String) -> String {
        let line = "NAVT flow=\(flow) event=\(event) t=\(String(format: "%.3f", Date().timeIntervalSince1970))"
        print(line)
        return line
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }
}
