import XCTest

/// Aziz, 2026-12-04 (iPhone 17 Pro Max, dark): "many elements get hidden with a stop sign ... during
/// horizontal slide previews and safari-style layout previews ... The preview also looks like it has
/// a giant scroll knob to the right ... the share button in the preview is blue incorrectly. Previews
/// need to always be frozen but accurately depicted snapshots of those tabs."
///
/// The dock's frozen stills and the tab grid's agent card pictures were drawn by SwiftUI's
/// `ImageRenderer`: a chat answer's More button (a `Menu`, drawn by UIKit) came out as a yellow
/// square with a red prohibited sign, and its share glyph in the system blue. Both are drawn now by
/// `TabsKitStill`, as the page draws them.
///
/// Aziz, later that day, on the zoomed-out grid: a running subagent's moving dots, the "Working" row's
/// spinner and "the Apple system loading icon" drew as the same prohibited sign ("potentially, every
/// icon needs to have a zoomed out thing as well?"). Every moving view in a tab's preview draws its
/// frame at rest (`cmuxMobileStill`); the mock's working chat (Greeting Message) is mid-turn here, its
/// three subagents running under the Working row (`CMUX_MOBILE_MOCK_WORKING_SUBAGENTS`).
///
/// Each run opens the mock's mixed pane (three agent chats, two terminals, a web page), slides the
/// dock onto each tab and shoots the landing while it still shows the tab's still, then opens the
/// grid and shoots its cards. Every frame is attached (`stills-...`). On the stills of the chats (and
/// the chats' grid cards): no pixel of the placeholder's yellow, and no blue glyph (the page draws
/// its action row in the app's neutral tint; a frame of the page itself has none either).
final class TabPreviewStillsUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor func testStillsDark() throws { try stills("dark") }
    @MainActor func testStillsLight() throws { try stills("light") }

    @MainActor
    private func stills(_ appearance: String) throws {
        let app = open(appearance)
        // The stills are drawn between gestures, nearest the active tab (the first) first.
        pause(2.5)
        let strip = app.descendants(matching: .any)["tabs.strip"]
        let s = strip.frame
        let origin = app.coordinate(withNormalizedOffset: .zero)
        // The three panes' nine tabs and New Tab, across the screen 16 points in from each edge.
        let cell = (app.frame.width - 32) / 10
        // The chats first, one after another, so the page behind each landing is a chat's too (a web
        // page behind it is blue); then a terminal and the web page.
        let visits: [(index: Int, kind: String, chat: Bool)] = [
            (1, "agent-ho", true), (2, "agent-greeting", true), (0, "agent-wellbeing", true),
            (3, "terminal-zsh", false), (4, "browser-docs", false),
        ]
        for visit in visits {
            let name = "\(appearance)-dock-\(visit.index)-\(visit.kind)"
            let x = 16 + (CGFloat(visit.index) + 0.5) * cell
            print("CMUX_STILLS_HOLD \(name) t=\(String(format: "%.3f", Date().timeIntervalSince1970))")
            origin.withOffset(CGVector(dx: app.frame.midX, dy: s.midY)).press(
                forDuration: 0.7, thenDragTo: origin.withOffset(CGVector(dx: x, dy: s.midY)), withVelocity: 400, thenHoldForDuration: 0.8)
            // The landing starts on the still and grows it into the page: shot right after the lift
            // (XCUITest takes no screenshot while its own gesture holds; the video has every frame).
            for k in 0 ..< 3 {
                let shot = app.screenshot()
                keep(shot, "\(name)-landing-\(k)")
                let pixels = Pixels(shot)
                let full = CGRect(origin: .zero, size: app.frame.size)
                let yellow = pixels.count(in: full, scale: pixels.scale(app), Pixels.placeholderYellow)
                print("CMUX_STILLS \(name)-landing-\(k) yellow=\(yellow) blue=\(pixels.count(in: full, scale: pixels.scale(app), Pixels.blue))")
                XCTAssertEqual(yellow, 0, "\(name) landing \(k): no prohibited-sign placeholder")
                if visit.chat {
                    let blue = pixels.count(in: full, scale: pixels.scale(app), Pixels.blue)
                    XCTAssertLessThan(blue, 40, "\(name) landing \(k): no blue glyph on the chat's still")
                }
            }
            pause(1.5)
            let page = app.screenshot()
            keep(page, "\(name)-page")
            if visit.chat {
                // The live page draws its action row in the app's neutral tint too: the still matches it.
                let pagePixels = Pixels(page)
                let blue = pagePixels.count(in: CGRect(origin: .zero, size: app.frame.size), scale: pagePixels.scale(app), Pixels.blue)
                XCTAssertLessThan(blue, 40, "\(name): the live page has no blue glyph either")
            }
            pause(0.5)
        }

        // The grid: TabsKit's Tabs button. Its agent cards are pictures drawn once the grid rests.
        let tabs = app.buttons.matching(NSPredicate(format: "label ==[c] 'Tabs' OR label BEGINSWITH[c] 'Show All Tabs' OR label BEGINSWITH[c] 'Tab overview'")).firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 15), "Tabs button\n\(app.debugDescription)")
        tabs.tap()
        let cards = app.buttons.matching(NSPredicate(format: "label ENDSWITH ', tab'"))
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 15), "grid cards\n\(app.debugDescription)")
        // The grid opens on the active tab (the web page, in the second row): its first row, the
        // three chats' cards (labelled by their tabs' titles), is scrolled to.
        let chats = ["Say hi", "Short title", "Say hey"].map { cards.element(matching: NSPredicate(format: "label == %@", "\($0), tab")) }
        for _ in 0 ..< 4 where !(chats[0].exists && chats[0].frame.minY >= 0) {
            app.scrollViews.firstMatch.swipeDown()
            pause(0.6)
        }
        // The chats' pictures are drawn while the grid rests.
        pause(3.0)
        let shot = app.screenshot()
        keep(shot, "\(appearance)-grid")
        let pixels = Pixels(shot)
        // Nothing on the grid is the placeholder (every card, of every kind).
        let full = CGRect(origin: .zero, size: app.frame.size)
        XCTAssertEqual(pixels.count(in: full, scale: pixels.scale(app), Pixels.placeholderYellow), 0,
                       "\(appearance) grid: no prohibited-sign placeholder")
        let closes = app.buttons.matching(identifier: "xmark").allElementsBoundByIndex.map(\.frame)
        for (title, card) in zip(["Say hi", "Short title", "Say hey"], chats) {
            XCTAssertTrue(card.exists, "\(title)'s card\n\(app.debugDescription)")
            // The card's picture: its Close button sits on its top right corner, and the card is
            // centred on its element (which is wider: it holds the title row and the lift's room).
            let f = card.frame
            guard let close = closes.first(where: { f.contains(CGPoint(x: $0.midX, y: $0.midY)) && $0.midY < f.midY }) else {
                XCTFail("\(appearance) grid, \(title): its Close button (\(f), \(closes))")
                continue
            }
            let width = 2 * (close.maxX - f.midX)
            let r = CGRect(x: close.maxX - width, y: close.minY, width: width, height: width * 1.4).intersection(full)
            XCTAssertTrue(r.width > 40 && r.height > 40, "\(appearance) grid, \(title): the card is on screen (\(f))")
            guard r.width > 40, r.height > 40 else { continue }
            let yellow = pixels.count(in: r, scale: pixels.scale(app), Pixels.placeholderYellow)
            let blue = pixels.count(in: r, scale: pixels.scale(app), Pixels.blue)
            print("CMUX_STILLS \(appearance)-grid \(title) rect=\(r) yellow=\(yellow) blue=\(blue)")
            XCTAssertEqual(yellow, 0, "\(appearance) grid, \(title): no prohibited-sign placeholder")
            XCTAssertLessThan(blue, 20, "\(appearance) grid, \(title): no blue glyph")
        }
    }

    // MARK: Helpers

    @MainActor
    private func open(_ appearance: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_WORKING_SUBAGENTS"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", appearance,
                                "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                "-devswitch.tabs.quickSlide", "dock"]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["tabs.strip"].waitForExistence(timeout: 15))
        return app
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    private func keep(_ shot: XCUIScreenshot, _ name: String) {
        print("CMUX_STILLS_SHOT \(name) t=\(String(format: "%.3f", Date().timeIntervalSince1970))")
        let a = XCTAttachment(screenshot: shot)
        a.name = "stills-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }

    /// A screenshot's pixels, RGBA.
    private struct Pixels {
        let width: Int
        let height: Int
        let bytes: [UInt8]

        @MainActor init(_ shot: XCUIScreenshot) {
            guard let cg = shot.image.cgImage else {
                width = 0; height = 0; bytes = []
                return
            }
            width = cg.width
            height = cg.height
            var bytes = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
            bytes.withUnsafeMutableBytes { buffer in
                let context = CGContext(data: buffer.baseAddress, width: cg.width, height: cg.height, bitsPerComponent: 8,
                                        bytesPerRow: cg.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                context?.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
            }
            self.bytes = bytes
        }

        /// Pixels per point.
        @MainActor func scale(_ app: XCUIApplication) -> CGFloat {
            CGFloat(width) / max(1, app.frame.width)
        }

        /// The pixels of `rect` (points) that `match`.
        func count(in rect: CGRect, scale: CGFloat, _ match: (Int, Int, Int) -> Bool) -> Int {
            let x0 = max(0, Int(rect.minX * scale)), x1 = min(width, Int(rect.maxX * scale))
            let y0 = max(0, Int(rect.minY * scale)), y1 = min(height, Int(rect.maxY * scale))
            guard x0 < x1, y0 < y1 else { return 0 }
            var n = 0
            for y in y0 ..< y1 {
                for x in x0 ..< x1 {
                    let p = (y * width + x) * 4
                    if match(Int(bytes[p]), Int(bytes[p + 1]), Int(bytes[p + 2])) { n += 1 }
                }
            }
            return n
        }

        /// The placeholder `ImageRenderer` drew for a view UIKit draws: a yellow square (255, 204, 0).
        static func placeholderYellow(_ r: Int, _ g: Int, _ b: Int) -> Bool { r > 230 && (180 ... 225).contains(g) && b < 60 }
        /// The system blue's glyphs (light 0,136,255; dark 0,145,255; dimmed on a dark page).
        static func blue(_ r: Int, _ g: Int, _ b: Int) -> Bool { b > 60 && b - r > 50 && b - g > 25 }
    }
}
