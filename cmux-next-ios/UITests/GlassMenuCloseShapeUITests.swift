import ImageIO
import UIKit
import XCTest

/// A glass circle that opens a menu closes back into its circle. Aziz, 2026-12-04, on his phone:
/// "on chief, theres a brief moment where top right more button becomes a square as it morphs back
/// from becoming a menu." Chief's header "…" is a plain button over a glass circle, and UIKit morphs
/// a button's menu out of the button's preview and back into it: with no preview shape that is the
/// button's bounds, a 44 pt square, drawn on a platter of its own until the morph ends.
///
/// Each cycle opens the menu, closes it with a tap outside, and reads the screen as often as it can
/// for 1.6 s. A read is square when the four corners of the button's frame (inside the frame, outside
/// its circle) changed against the button at rest while the points just outside the frame did not:
/// a shape the size of the frame with corners. The morph's own blob is bigger than the frame (the
/// points outside change too), so it is not counted. Two square reads in one close fail it.
///
/// Every close prints `GLASSMENU name round read t=... corners=... ring=... square=...`, and
/// `NAVT flow=glassmenu-NAME-ROUND event=stimulus|end t=<epoch>` marks the close for the fleet step's
/// `video` (ui-video.mp4, ui-video-start.txt), so the close can be cut out and read frame by frame.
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

    // MARK: The app's other glass circles that open a menu

    /// The team drawer's (+) (TeamSidebar): a SwiftUI Menu whose label is on a glass circle.
    @MainActor func testTeamsAddClosesIntoItsCircleLight() { teamsAdd(appearance: "light") }
    @MainActor func testTeamsAddClosesIntoItsCircleDark() { teamsAdd(appearance: "dark") }

    @MainActor
    private func teamsAdd(appearance: String) {
        let app = launch(appearance: appearance, ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-sidebar-open"])
        let choose = app.scrollViews["setup.teams.choose"]
        if choose.waitForExistence(timeout: 5), app.buttons["Manaflow"].exists { app.buttons["Manaflow"].tap() }
        let add = app.buttons["Add team"].firstMatch
        if !add.waitForExistence(timeout: 15) || !add.isHittable {
            let teams = app.buttons["Teams"].firstMatch
            if teams.waitForExistence(timeout: 20) { teams.tap() }
        }
        guard add.waitForExistence(timeout: 10), add.isHittable else {
            return XCTFail("\(appearance): the team drawer's (+)\n\(app.debugDescription)")
        }
        // The drawer's empty space under its team rows, clear of the menu under (+) (the menu takes
        // the tap that closes it).
        let outside = app.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.6))
        for round in 1...2 {
            cycle(app, add, item: "Create team", outside: outside, name: "teams-add-\(appearance)", round: round)
        }
        app.terminate()
    }

    /// The tab grid's top-row More (TabOverview): a SwiftUI Menu on a glass circle.
    @MainActor func testTabGridMoreClosesIntoItsCircleLight() { tabGridMore(appearance: "light") }
    @MainActor func testTabGridMoreClosesIntoItsCircleDark() { tabGridMore(appearance: "dark") }

    @MainActor
    private func tabGridMore(appearance: String) {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        let launched = launch(app, appearance: appearance, ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                                            "-cmuxMobile.settings.horizontalTabs", "<true/>"])
        launched.passFirstRunSetup(appearTimeout: 3)
        let row = app.buttons["workspace.row.ws-web"]
        guard app.buttons["workspace.row.ws-cmux"].waitForExistence(timeout: 30) else {
            return XCTFail("\(appearance): the Workspaces list\n\(app.debugDescription)")
        }
        for _ in 0..<8 where !(row.exists && row.isHittable) {
            app.swipeUp(velocity: .slow)
            pause(0.4)
        }
        guard row.exists, row.isHittable else { return XCTFail("\(appearance): the ws-web row\n\(app.debugDescription)") }
        row.tap()
        let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs'")).firstMatch
        guard tabs.waitForExistence(timeout: 20) else { return XCTFail("\(appearance): Tabs\n\(app.debugDescription)") }
        tabs.tap()
        _ = app.staticTexts["workspace.grid.title"].waitForExistence(timeout: 10)
        pause(1.5)
        let more = app.descendants(matching: .any)["tabs.overview.more"].firstMatch
        guard more.waitForExistence(timeout: 10), more.isHittable else {
            return XCTFail("\(appearance): the grid's More\n\(app.debugDescription)")
        }
        // The grid's empty space under its two cards: the menu spans the top row (a tap there picks
        // Close All Tabs).
        let outside = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
        for round in 1...2 {
            cycle(app, more, item: "Close All Tabs", outside: outside, name: "grid-more-\(appearance)", round: round)
        }
        app.terminate()
    }

    /// New Task's attach (+) (TaskComposerScreen): a SwiftUI Menu whose label draws a 38 pt glass
    /// circle in its 44 pt frame.
    @MainActor func testNewTaskAttachClosesIntoItsCircleLight() { newTaskAttach(appearance: "light") }
    @MainActor func testNewTaskAttachClosesIntoItsCircleDark() { newTaskAttach(appearance: "dark") }

    @MainActor
    private func newTaskAttach(appearance: String) {
        let app = launch(appearance: appearance, ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-fresh-task-setup",
                                                       "-cmux-mobile-open-new-task"])
        let attach = app.buttons["taskComposer.attach"].firstMatch
        let next = app.buttons["Continue"].firstMatch
        if next.waitForExistence(timeout: 3), next.isHittable { next.tap() }
        guard attach.waitForExistence(timeout: 30), attach.isHittable else {
            return XCTFail("\(appearance): New Task's attach\n\(app.debugDescription)")
        }
        // The sheet's top band, under its grabber: nothing there takes a tap.
        let outside = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12))
        for round in 1...2 {
            cycle(app, attach, item: "Photo Library", outside: outside, name: "newtask-attach-\(appearance)", round: round)
        }
        app.terminate()
    }

    /// The current tab's chip in the top bar (ChipMenu): a UIKit button under the chip opens the
    /// tab's menu; the chip sits on the strip's glass capsule.
    @MainActor func testTabChipClosesIntoItsCapsuleLight() { tabChip(appearance: "light") }
    @MainActor func testTabChipClosesIntoItsCapsuleDark() { tabChip(appearance: "dark") }

    @MainActor
    private func tabChip(appearance: String) {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        let launched = launch(app, appearance: appearance, ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                                            "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                                            "-devswitch.shell.toolbarPlacement", "top"])
        launched.passFirstRunSetup(appearTimeout: 3)
        let row = app.buttons["workspace.row.ws-strip"]
        guard row.waitForExistence(timeout: 30) else { return XCTFail("\(appearance): the ws-strip row\n\(app.debugDescription)") }
        row.tap()
        guard app.descendants(matching: .any)["tabs.strip"].firstMatch.waitForExistence(timeout: 15) else {
            return XCTFail("\(appearance): the tab strip\n\(app.debugDescription)")
        }
        pause(1.5)
        let chip = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.' AND selected == true")).firstMatch
        guard chip.waitForExistence(timeout: 10), chip.isHittable else {
            return XCTFail("\(appearance): the current tab's chip\n\(app.debugDescription)")
        }
        // Below the tab's long menu (ChipTabMenuUITests closes it there): a tap inside it picks a row.
        let outside = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
        for round in 1...2 {
            cycle(app, chip, item: "Session Info", outside: outside, name: "tab-chip-\(appearance)", round: round)
        }
        app.terminate()
    }

    // MARK: One open and close

    /// How far (0-255, largest channel) a patch may move and still count as unchanged.
    static let still: Double = 6

    /// Opens `button`'s menu (it shows `item`), closes it with a tap at `outside` (a point outside
    /// the open menu), and reads the screen for 1.8 s after; fails when two or more reads drew the
    /// button as a square. Every read, and the close's times, go in a text attachment
    /// (`glassmenu-NAME-ROUND`): a UI test's own output reaches no file of the fleet step.
    @MainActor
    private func cycle(_ app: XCUIApplication, _ button: XCUIElement, item: String, outside: XCUICoordinate,
                       name: String, round: Int) {
        pause(0.8)
        let frame = button.frame
        let screen = app.frame
        let flow = "glassmenu-\(name)-\(round)"
        var lines = ["GLASSMENU \(name) frame=\(frame) screen=\(screen.size)"]
        guard let rest = Shot(XCUIScreen.main.screenshot(), screenWidth: screen.width) else {
            return XCTFail("\(name) round \(round): the screenshot has no pixels")
        }
        lines.append("rest pixels=\(rest.pixels.width)x\(rest.pixels.height) scale=\(rest.pixels.scale) luma=\(Int(Self.luma(rest.pixels, around: frame) ?? -1))")
        if round == 1 { attach(rest.image, "\(name)-rest") }
        button.tap()
        guard waitFor(5, { Self.menuShows(app, item) }) else {
            attachText(lines.joined(separator: "\n"), flow)
            return XCTFail("\(name) round \(round): the menu (\(item)) did not open\n\(app.debugDescription)")
        }
        pause(0.8)
        if round == 1 { attach(XCUIScreen.main.screenshot().image, "\(name)-open") }
        lines.append(mark(flow, "stimulus"))
        let t0 = Date()
        outside.tap()
        var reads: [(t: TimeInterval, image: UIImage, read: ShapeRead)] = []
        while Date().timeIntervalSince(t0) < 1.8 {
            let t = Date().timeIntervalSince(t0)
            guard let shot = Shot(XCUIScreen.main.screenshot(), screenWidth: screen.width) else {
                lines.append(String(format: "t=%.3f no pixels", t))
                continue
            }
            switch Self.read(shot.pixels, rest: rest.pixels, frame: frame) {
            case .success(let read):
                reads.append((t, shot.image, read))
                lines.append(String(format: "read=%d t=%.3f corners=%@ ring=%@ square=%@", reads.count - 1, t,
                                    read.corners.map { String(Int($0)) }.joined(separator: ","),
                                    read.ring.map { String(Int($0)) }.joined(separator: ","), read.isSquare ? "yes" : "no"))
            case .failure(let why):
                lines.append(String(format: "t=%.3f unread: %@", t, why.text))
            }
        }
        lines.append(mark(flow, "end"))
        let squares = reads.filter(\.read.isSquare)
        lines.append("squares=\(squares.count) of \(reads.count)")
        attachText(lines.joined(separator: "\n"), flow)
        if let first = squares.first { attach(first.image, String(format: "%@-%d-square-%.2fs", name, round, first.t)) }
        if round == 1, let last = reads.last { attach(last.image, "\(name)-closed") }
        XCTAssertFalse(reads.isEmpty, "\(name) round \(round): no screenshot read (\(lines.suffix(3).joined(separator: "; ")))")
        XCTAssertLessThan(squares.count, 2,
                          "\(name) round \(round): the button was drawn as a square in \(squares.count) of \(reads.count) reads after its menu closed (first at \(String(format: "%.2f", squares.first?.t ?? 0)) s)")
        XCTAssertTrue(waitFor(5, { !Self.menuShows(app, item) }), "\(name) round \(round): the menu closes")
    }

    // MARK: Reading the button's shape

    struct ShapeRead {
        /// How far each corner patch of the frame (inside it, outside its circle) moved from rest.
        var corners: [Double]
        /// How far each patch just outside the frame (left, below, right) moved from rest.
        var ring: [Double]
        var isSquare: Bool {
            corners.allSatisfy { $0 > GlassMenuCloseShapeUITests.still }
                && ring.allSatisfy { $0 <= GlassMenuCloseShapeUITests.still }
        }
    }

    struct Unread: Error {
        let text: String
    }

    /// The button's shape in `now` against `rest` (the same screen with the button at rest).
    static func read(_ now: Pixels, rest before: Pixels, frame f: CGRect) -> Result<ShapeRead, Unread> {
        func moved(_ x: CGFloat, _ y: CGFloat) -> Double? {
            guard let a = now.mean(x: x, y: y), let b = before.mean(x: x, y: y) else { return nil }
            return zip(a, b).map { abs($0 - $1) }.max()
        }
        // 3 pt in from both edges: outside a circle of the frame (26.9 pt from its middle at 44 pt)
        // and outside a capsule's rounded ends.
        let inset: CGFloat = 3
        let cornerPoints = [(f.minX + inset, f.minY + inset), (f.maxX - inset, f.minY + inset),
                            (f.minX + inset, f.maxY - inset), (f.maxX - inset, f.maxY - inset)]
        // 8 pt outside the frame: left, below and right (above is the status bar).
        var ringPoints = [(f.minX - 8, f.midY), (f.midX, f.maxY + 8)]
        if f.maxX + 10 < now.widthPoints { ringPoints.append((f.maxX + 8, f.midY)) }
        let corners = cornerPoints.compactMap { moved($0.0, $0.1) }
        let ring = ringPoints.compactMap { moved($0.0, $0.1) }
        guard corners.count == 4, !ring.isEmpty else {
            return .failure(Unread(text: "off the image: corners \(corners.count)/4, ring \(ring.count) at frame \(f), image \(now.width)x\(now.height) scale \(now.scale)"))
        }
        return .success(ShapeRead(corners: corners, ring: ring))
    }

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
