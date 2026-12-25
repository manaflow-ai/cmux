import ImageIO
import UIKit
import XCTest

/// Browse Folders…'s two actions at the bottom: New Agent Chat and New Terminal, each a labeled
/// button on one glass of its own, both on screen at once with their whole titles.
///
/// Aziz, 2026-12-07, on his phone (dark): "the ... bottom left button has glass over glass improperly,
/// it should be one glass entity, also it's behavior is not obvious make it clearer". The bottom
/// toolbar held "New Agent Chat" with `.buttonStyle(.bordered)` beside a prominent "Open in New
/// Workspace". The bar gives each item its own Liquid Glass, and the bordered style drew a second
/// filled capsule inside it; the bar sized that item from what the other left, so its title was cut
/// to "…" inside the fill. Nothing on screen said the dot button starts an agent chat. A toolbar
/// never wraps its items: at the largest text size on a narrow screen it moved one into its "…"
/// overflow menu instead.
///
/// Mock data, the Mac Studio's folders, opened by `-cmux-mobile-folders-open` (no taps), its Mac
/// starting agent chats in any folder (`-cmux-mobile-agent-chats`). Each state attaches the screen
/// and the buttons cropped, and prints a `FOLDERBAR` line with what it read. Checked, light and dark,
/// at the default text size and the largest one short of the accessibility sizes, and in French (the
/// longest titles of the app's languages):
/// - both actions are buttons with their titles, hittable, apart on screen (side by side, New Agent
///   Chat first; or one above the other, New Terminal on top), neither cut down to a round symbol
///   item (each at least ``minAspect`` times as wide as it is tall), no overflow button beside them;
/// - one glass under each: along the button's middle line, from the surface outside it into its
///   glass, only those two flat surfaces; a bordered button in a bar item drew its own fill inside
///   the item's glass, a third (``edgeRead``);
/// - a glass of its own for each: between the two buttons something other than New Agent Chat's
///   glass shows (the sheet, a rim, New Terminal's glass). iOS 27 put the two disabled titles in one
///   capsule while the folder loaded, reading as one control (``gapRead``);
/// - each title can be read on its glass: across the button's middle the title's ink stands
///   ``inkContrast`` or more off the fill. The prominent style's own white title vanished on the
///   default accent, white in dark mode (``inkRead``).
/// Also: a Mac that starts no agent chats shows New Terminal alone; while the folder loads both wait,
/// dimmed and not enabled, still apart; and each action opens its own workspace (a chat, a terminal).
///
///     scripts/ios-live/ios-live test test ui=MacFolderBrowserBarUITests video
///     cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA \
///       --arg test --arg ui=MacFolderBrowserBarUITests --arg video --artifact artifacts/ios-sim/evidence.zip
final class MacFolderBrowserBarUITests: XCTestCase {
    static let chatTitle = "New Agent Chat"
    static let terminalTitle = "New Terminal"
    /// A labeled button is a capsule several times wider than it is tall; the cut-down item was a
    /// circle (about 1:1).
    static let minAspect: CGFloat = 2

    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testBothActionsLabeledOnOneGlassEachLight() { bothActions(look: "light", size: nil) }
    @MainActor func testBothActionsLabeledOnOneGlassEachDark() { bothActions(look: "dark", size: nil) }
    @MainActor func testBothActionsLabeledOnOneGlassEachLargestTextLight() { bothActions(look: "light", size: "UICTContentSizeCategoryXXXL") }
    @MainActor func testBothActionsLabeledOnOneGlassEachLargestTextDark() { bothActions(look: "dark", size: "UICTContentSizeCategoryXXXL") }

    @MainActor
    private func bothActions(look: String, size: String?) {
        let name = "folderbar-\(look)\(size == nil ? "" : "-xxxl")"
        let app = launch(look: look, size: size)
        XCTAssertTrue(element(app, "folders.row.Developer").waitForExistence(timeout: 30), "\(name): the Mac's home folder\n\(app.debugDescription)")
        pause(1.5)
        check(app, name: name, agents: true)
        app.terminate()
    }

    /// Search narrows the open folder (Aziz, 2026-12-21): "do" keeps Documents and Downloads, a
    /// name with no match says so, and clearing it brings every item back.
    @MainActor func testSearchNarrowsTheOpenFolderLight() { search(look: "light") }
    @MainActor func testSearchNarrowsTheOpenFolderDark() { search(look: "dark") }

    @MainActor
    private func search(look: String) {
        let name = "foldersearch-\(look)"
        let app = launch(look: look, size: nil)
        XCTAssertTrue(element(app, "folders.row.Developer").waitForExistence(timeout: 30), "\(name): the Mac's home folder\n\(app.debugDescription)")
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5), "\(name): a search field\n\(app.debugDescription)")
        field.tap()
        field.typeText("do")
        pause(1)
        // Both are macOS-protected in the mock: locked rows, still listed.
        XCTAssertTrue(element(app, "folders.locked.Documents").exists && element(app, "folders.locked.Downloads").exists,
                      "\(name): matches stay\n\(app.debugDescription)")
        XCTAssertFalse(element(app, "folders.row.Developer").exists, "\(name): others go")
        attach(XCUIScreen.main.screenshot().image, "\(name)-1-matches")
        field.typeText("zzz")
        XCTAssertTrue(element(app, "folders.noMatches").waitForExistence(timeout: 5), "\(name): no results\n\(app.debugDescription)")
        attach(XCUIScreen.main.screenshot().image, "\(name)-2-none")
        // Cleared (iOS 27's search bar closes with an X, not Cancel): every item is back.
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 5))
        XCTAssertTrue(element(app, "folders.row.Developer").waitForExistence(timeout: 5), "\(name): all back")
        app.terminate()
    }

    /// French, the longest titles of the app's languages ("Nouveau chat avec l’agent" is 25
    /// characters): both whole, each on its own glass, at the default text size and the largest.
    @MainActor
    func testBothActionsWholeInFrench() {
        for size in [nil, "UICTContentSizeCategoryXXXL"] {
            let name = "folderbar-fr\(size == nil ? "" : "-xxxl")"
            let app = launch(look: "dark", size: size, language: "fr")
            XCTAssertTrue(element(app, "folders.row.Developer").waitForExistence(timeout: 30), "\(name): the Mac's home folder\n\(app.debugDescription)")
            pause(1.5)
            check(app, name: name, agents: true, titles: Self.frenchTitles)
            app.terminate()
        }
    }

    static let frenchTitles = (chat: "Nouveau chat avec l’agent", terminal: "Nouveau terminal")

    /// A Mac that does not start agent chats in any folder: New Terminal alone, labeled.
    @MainActor
    func testTerminalAloneWhenTheMacStartsNoAgentChats() {
        for look in ["light", "dark"] {
            let name = "folderbar-terminal-only-\(look)"
            let app = launch(look: look, size: nil, agents: false)
            XCTAssertTrue(element(app, "folders.row.Developer").waitForExistence(timeout: 30), "\(name): the Mac's home folder\n\(app.debugDescription)")
            pause(1.5)
            check(app, name: name, agents: false)
            app.terminate()
        }
    }

    /// While the folder loads, both actions show, dimmed and not enabled (nothing to open yet), then
    /// turn on with the listing.
    @MainActor
    func testActionsWaitWhileTheFolderLoads() {
        for look in ["light", "dark"] {
            let name = "folderbar-loading-\(look)"
            let app = launch(look: look, size: nil, slow: true)
            let chat = barButton(app, "folders.openAgent"), terminal = barButton(app, "folders.open")
            XCTAssertTrue(terminal.waitForExistence(timeout: 30), "\(name): the browser\n\(app.debugDescription)")
            XCTAssertTrue(element(app, "folders.loading").exists, "\(name): the folder is still loading\n\(app.debugDescription)")
            pause(0.8)
            let shot = XCUIScreen.main.screenshot()
            attach(shot.image, name)
            attachText(app.debugDescription, "\(name)-frames")
            XCTAssertTrue(chat.exists, "\(name): New Agent Chat shows while loading\n\(app.debugDescription)")
            XCTAssertFalse(chat.isEnabled, "\(name): New Agent Chat waits for the listing")
            XCTAssertFalse(terminal.isEnabled, "\(name): New Terminal waits for the listing")
            XCTAssertEqual(chat.label, Self.chatTitle, "\(name): the title shows while loading")
            XCTAssertEqual(terminal.label, Self.terminalTitle, "\(name): the title shows while loading")
            if chat.exists, terminal.exists, let pixels = Pixels(shot, screenWidth: Self.screenWidth(shot)) {
                let gap = Self.gapRead(pixels, chat: chat.frame, terminal: terminal.frame)
                print("FOLDERBAR \(name) chat=\(chat.frame) terminal=\(terminal.frame) gap=\(gap.description)")
                XCTAssertFalse(gap.shared, "\(name): the two disabled titles share one capsule (\(gap.description))")
            }
            XCTAssertTrue(element(app, "folders.row.Developer").waitForExistence(timeout: 30), "\(name): the listing comes\n\(app.debugDescription)")
            XCTAssertTrue(waitFor(5) { chat.isEnabled && terminal.isEnabled }, "\(name): both turn on with the listing")
            attach(XCUIScreen.main.screenshot().image, "\(name)-loaded")
            app.terminate()
        }
    }

    /// Each action starts its own kind of workspace in the folder on screen and closes the browser.
    @MainActor
    func testEachActionOpensItsWorkspace() {
        for (id, chat) in [("folders.openAgent", true), ("folders.open", false)] {
            let name = "folderbar-tap-\(chat ? "chat" : "terminal")"
            let app = launch(look: "dark", size: nil)
            let developer = element(app, "folders.row.Developer")
            XCTAssertTrue(developer.waitForExistence(timeout: 30), "\(name): the Mac's home folder\n\(app.debugDescription)")
            developer.tap()
            XCTAssertTrue(element(app, "folders.row.cmux").waitForExistence(timeout: 10), "\(name): ~/Developer\n\(app.debugDescription)")
            pause(0.8)
            attach(XCUIScreen.main.screenshot().image, "\(name)-0-before")
            let button = barButton(app, id)
            XCTAssertTrue(button.isHittable, "\(name): \(id) is on screen\n\(app.debugDescription)")
            button.tap()
            let page = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'workspace.new-'")).firstMatch
            XCTAssertTrue(page.waitForExistence(timeout: 20), "\(name): the new workspace is pushed\n\(app.debugDescription)")
            XCTAssertFalse(element(app, "folders.sheet").exists, "\(name): the browser closed")
            let wanted = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", chat ? "agentChat." : "terminal.")).firstMatch
            XCTAssertTrue(wanted.waitForExistence(timeout: 20), "\(name): the workspace shows \(chat ? "an agent chat" : "a terminal")\n\(app.debugDescription)")
            pause(0.8)
            attach(XCUIScreen.main.screenshot().image, "\(name)-1-after")
            app.terminate()
        }
    }

    // MARK: The check

    @MainActor
    private func check(_ app: XCUIApplication, name: String, agents: Bool,
                       titles named: (chat: String, terminal: String) = (MacFolderBrowserBarUITests.chatTitle, MacFolderBrowserBarUITests.terminalTitle)) {
        let shot = XCUIScreen.main.screenshot()
        attach(shot.image, name)
        let screenWidth = Self.screenWidth(shot)
        let window = Self.window(app)
        let chat = barButton(app, "folders.openAgent"), terminal = barButton(app, "folders.open")
        let items = agents ? [chat, terminal] : [terminal]
        let titles = agents ? [named.chat, named.terminal] : [named.terminal]
        let frames = items.map { $0.exists ? $0.frame : .zero }
        let band = frames.filter { !$0.isEmpty }.reduce(CGRect.null) { $0.union($1) }
        if !band.isNull {
            attach(Self.crop(shot.image, to: CGRect(x: window.minX, y: band.minY - 16, width: window.width, height: band.height + 32),
                             screenWidth: screenWidth), "\(name)-bar")
        }
        // Any other button of the browser in the buttons' band: an overflow menu, or an item cut down.
        // Only the sheet's own buttons (the tab bar under the sheet sits at the same height), and not
        // the folder rows the list scrolls under the buttons.
        let others = band.isNull ? [] : element(app, "folders.sheet").buttons.allElementsBoundByIndex.filter { other in
            let frame = other.frame
            return !frame.isEmpty && band.insetBy(dx: -4, dy: -4).contains(CGPoint(x: frame.midX, y: frame.midY))
                && !["folders.openAgent", "folders.open"].contains(other.identifier)
                && !other.identifier.hasPrefix("folders.row.")
        }.map { "\($0.identifier)|\($0.label)|\($0.frame)" }
        var line = "FOLDERBAR \(name) screen=\(CGRect(x: 0, y: 0, width: screenWidth, height: shot.image.size.height)) window=\(window)"
        for (item, title) in zip(items, titles) {
            line += " [\(title): exists=\(item.exists) label=\(item.exists ? item.label : "") frame=\(item.exists ? item.frame : .zero) hittable=\(item.exists && item.isHittable)]"
        }
        line += " others=\(others)"
        XCTAssertEqual(chat.exists, agents, "\(name): New Agent Chat shows exactly when the Mac starts agent chats: \(line)")

        for (item, title) in zip(items, titles) {
            guard item.exists else {
                XCTFail("\(name): \(title) is not in the bar: \(line)\n\(app.debugDescription)")
                continue
            }
            XCTAssertEqual(item.label, title, "\(name): the button says what it starts: \(line)")
            XCTAssertTrue(item.isHittable, "\(name): \(title) is on screen and can be tapped: \(line)")
            XCTAssertTrue(item.isEnabled, "\(name): \(title) is enabled once the folder shows: \(line)")
            let frame = item.frame
            XCTAssertGreaterThanOrEqual(frame.width, frame.height * Self.minAspect,
                                        "\(name): \(title) is cut down to a round item (\(frame.width) x \(frame.height)), its title hidden: \(line)")
            XCTAssertGreaterThanOrEqual(frame.minX, window.minX, "\(name): \(title) starts in the app's window: \(line)")
            XCTAssertLessThanOrEqual(frame.maxX, window.maxX, "\(name): \(title) ends in the app's window: \(line)")
        }
        if agents, chat.exists, terminal.exists {
            // Side by side when both titles fit, New Agent Chat first and New Terminal, the prominent
            // one, at the trailing end; else one above the other, New Terminal on top. Either way apart.
            let (a, b) = (chat.frame, terminal.frame)
            let row = abs(a.midY - b.midY) <= 2, column = abs(a.midX - b.midX) <= 2
            XCTAssertTrue(row || column, "\(name): both in one row or one column: \(line)")
            XCTAssertFalse(a.insetBy(dx: 1, dy: 1).intersects(b.insetBy(dx: 1, dy: 1)), "\(name): apart, not one over the other: \(line)")
            XCTAssertTrue(row ? a.maxX <= b.minX + 1 : b.maxY <= a.minY + 1,
                          "\(name): side by side New Agent Chat then New Terminal, or New Terminal on top: \(line)")
        }
        XCTAssertTrue(others.isEmpty, "\(name): another button sits in the bar's row (an overflow menu?): \(line)")

        if let pixels = Pixels(shot, screenWidth: screenWidth) {
            var reads: [String] = []
            for (item, title) in zip(items, titles) where item.exists {
                let read = Self.edgeRead(pixels, frame: item.frame)
                let ink = Self.inkRead(pixels, frame: item.frame)
                reads.append("\(title): \(read.description) ink=\(Int(ink.rounded()))")
                XCTAssertFalse(read.nested, "\(name): \(title) draws a second fill inside its glass (\(read.description)): \(line)")
                XCTAssertGreaterThanOrEqual(ink, Self.inkContrast, "\(name): \(title)'s title can't be read on its fill (ink \(ink)): \(line)")
            }
            if agents, chat.exists, terminal.exists {
                let gap = Self.gapRead(pixels, chat: chat.frame, terminal: terminal.frame)
                reads.append("gap: \(gap.description)")
                XCTAssertFalse(gap.shared, "\(name): both titles share one capsule (\(gap.description)): \(line)")
            }
            line += " glass=\(reads)"
        } else {
            XCTFail("\(name): the screenshot has no pixels to read")
        }
        print(line)
        attachText(line + "\n\n" + app.debugDescription, "\(name)-frames")
    }

    // MARK: Pixels

    /// The least luma step (0-255) between two surfaces that tells them apart. One glass over the
    /// sheet reads its two sides 0 to 2 apart; a second fill, the sheet or another glass 14 or more.
    static let nestedFill: Double = 10
    /// How far a run of points may wander and still read as one flat surface (luma).
    static let flatness: Double = 2
    /// Two flat runs that touch and read this close (luma) are one surface under a soft shadow: iOS
    /// 26.5's light glass casts one that steps 2 at a time. Runs a rim apart stay two: iOS 27.2's
    /// light bar glass reads within 1 of the sheet, with a rim between.
    static let shadowStep: Double = 4

    struct EdgeRead {
        var line: [Int]
        var surfaces: [String]
        var nested: Bool
        var description: String { "surfaces=\(surfaces) nested=\(nested)" }
    }

    /// Reads the button's middle line from 12 pt outside its leading edge to 5 pt inside (before the
    /// title) and counts the flat surfaces on it: runs of 3 pt or more that wander at most
    /// ``flatness``, two that touch within ``shadowStep`` taken as one. One glass: the surface
    /// outside, then the glass (2, or 1 where the glass reads as the sheet). A bordered button in a
    /// bar item: the sheet, the item's glass ring (about 4 pt), then the button's own fill (3, steps
    /// of 9 or more): iOS 26.5 and 27.2, light and dark, iPhone 16 Plus and 17 Pro Max.
    static func edgeRead(_ pixels: Pixels, frame: CGRect) -> EdgeRead {
        let y = frame.midY
        let line = (-12...5).compactMap { pixels.luma(x: frame.minX + CGFloat($0), y: y) }
        guard line.count == 18 else { return EdgeRead(line: line.map { Int($0.rounded()) }, surfaces: [], nested: false) }
        var runs: [(start: Int, length: Int, mean: Double)] = []
        var start = 0
        while start < line.count {
            var end = start + 1, low = line[start], high = line[start]
            while end < line.count, max(high, line[end]) - min(low, line[end]) <= flatness {
                low = min(low, line[end]); high = max(high, line[end]); end += 1
            }
            if end - start >= 3 {
                let mean = line[start..<end].reduce(0, +) / Double(end - start)
                if let last = runs.last, last.start + last.length == start, abs(last.mean - mean) <= shadowStep {
                    runs[runs.count - 1] = (last.start, end - last.start, mean)
                } else {
                    runs.append((start, end - start, mean))
                }
            }
            start = end
        }
        let surfaces = runs.map { "\($0.start - 12)+\($0.length):\(Int($0.mean.rounded()))" }
        return EdgeRead(line: line.map { Int($0.rounded()) }, surfaces: surfaces, nested: runs.count >= 3)
    }

    /// The least luma step between a title's ink and its button's fill that reads as text: a title
    /// on glass or on the accent reads 150 or more; the white title on the white accent read 0.
    static let inkContrast: Double = 80

    /// The most any point on three lines across the button's middle (its midline and 3 pt above
    /// and below), 10 pt in from each end, stands off the fill read 4-6 pt in from its leading edge.
    static func inkRead(_ pixels: Pixels, frame: CGRect) -> Double {
        let fills = [4, 5, 6].compactMap { pixels.luma(x: frame.minX + CGFloat($0), y: frame.midY) }
        guard !fills.isEmpty, frame.width > 24 else { return 0 }
        let fill = fills.reduce(0, +) / Double(fills.count)
        var most = 0.0
        for dy in [-3.0, 0, 3] {
            for x in stride(from: frame.minX + 10, through: frame.maxX - 10, by: 1) {
                if let luma = pixels.luma(x: x, y: frame.midY + dy) { most = max(most, abs(luma - fill)) }
            }
        }
        return most
    }

    struct GapRead {
        var inside: Int
        var gap: [Int]
        var apart: Int
        var shared: Bool
        var description: String { "inside=\(inside) gap=\(gap.min() ?? -1)...\(gap.max() ?? -1) (\(gap.count) pt) apart=\(apart) shared=\(shared)" }
    }

    /// Reads the line from New Agent Chat into New Terminal (their middle line side by side, a line
    /// 24 pt in from their leading edge one above the other): the gap between them and 3 pt at each
    /// one's facing edge, against the chat's glass 4-6 pt inside its facing edge. Two glasses show a
    /// rim, the sheet or New Terminal's fill somewhere on it (19 or more apart, iOS 26.5 and 27.2,
    /// light and dark); one capsule around both reads the chat's glass all the way (0 apart). No gap
    /// at all reads as one capsule.
    static func gapRead(_ pixels: Pixels, chat: CGRect, terminal: CGRect) -> GapRead {
        let row = abs(chat.midY - terminal.midY) <= 2
        let chatFirst = row ? chat.midX < terminal.midX : chat.midY < terminal.midY
        let (first, second) = chatFirst ? (chat, terminal) : (terminal, chat)
        // A point `along` the line (x side by side, y one above the other).
        let x = max(chat.minX, terminal.minX) + 24, y = chat.midY
        let read = { (along: CGFloat) in row ? pixels.luma(x: along, y: y) : pixels.luma(x: x, y: along) }
        let (firstEnd, secondStart) = row ? (first.maxX, second.minX) : (first.maxY, second.minY)
        let gap = stride(from: firstEnd + 1, to: secondStart - 0.5, by: 1).compactMap(read)
        let edges = ([firstEnd - 2, firstEnd - 1, firstEnd] + [secondStart, secondStart + 1, secondStart + 2]).compactMap(read)
        let chatEdge = chatFirst ? firstEnd : secondStart
        let inside = [6, 5, 4].compactMap { read(chatEdge + (chatFirst ? -1 : 1) * CGFloat($0)) }
        let glass = inside.isEmpty ? 0 : inside.reduce(0, +) / Double(inside.count)
        let apart = (gap + edges).map { abs($0 - glass) }.max() ?? 0
        return GapRead(inside: Int(glass.rounded()), gap: gap.map { Int($0.rounded()) }, apart: Int(apart.rounded()),
                       shared: gap.isEmpty || apart < nestedFill)
    }

    /// A screenshot's RGBA bytes, read in points.
    struct Pixels {
        let bytes: [UInt8]
        let width: Int
        let height: Int
        let scale: CGFloat

        init?(_ screenshot: XCUIScreenshot, screenWidth: CGFloat) {
            let cg = screenshot.image.cgImage ?? {
                guard let source = CGImageSourceCreateWithData(screenshot.pngRepresentation as CFData, nil) else { return nil }
                return CGImageSourceCreateImageAtIndex(source, 0, nil)
            }()
            guard screenWidth > 0, let cg else { return nil }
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

        /// The mean luma (0-255) of the 1 x 1 pt patch centered on (x, y) points (y from the top).
        func luma(x: CGFloat, y: CGFloat) -> Double? {
            let x0 = Int(((x - 0.5) * scale).rounded()), y0 = Int(((y - 0.5) * scale).rounded())
            let side = max(1, Int(scale.rounded()))
            guard x0 >= 0, y0 >= 0, x0 + side <= width, y0 + side <= height else { return nil }
            var sum = 0.0
            for py in y0..<(y0 + side) {
                for px in x0..<(x0 + side) {
                    let i = (py * width + px) * 4
                    sum += 0.2126 * Double(bytes[i]) + 0.7152 * Double(bytes[i + 1]) + 0.0722 * Double(bytes[i + 2])
                }
            }
            return sum / Double(side * side)
        }
    }

    // MARK: Helpers

    @MainActor
    private func launch(look: String, size: String?, agents: Bool = true, slow: Bool = false,
                        language: String = "en") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(\(language))", "-AppleLocale", language == "fr" ? "fr_FR" : "en_US",
                                "-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore", "-cmuxMobile.settings.appearance", look,
                                "-cmux-mobile-reset-folder-access", "-cmux-mobile-folders-choice", "allow", "-cmux-mobile-folders-open"]
        if agents { app.launchArguments.append("-cmux-mobile-agent-chats") }
        if slow { app.launchArguments.append("-cmux-mobile-folders-slow") }
        if let size { app.launchArguments += ["-UIPreferredContentSizeCategoryName", size] }
        app.launch()
        app.passFirstRunSetup()
        XCTAssertTrue(element(app, "folders.sheet").waitForExistence(timeout: 30), "the folder browser opens\n\(app.debugDescription)")
        return app
    }

    @MainActor
    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    /// The button itself, inside the browser sheet. iOS 26 wrapped each toolbar button in an element
    /// with the same id that always reads enabled, and it came first in the tree.
    @MainActor
    private func barButton(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        element(app, "folders.sheet").buttons[id].firstMatch
    }

    /// The whole screen's width in points, to read the screenshot by. Not `app.frame`: on an iPad
    /// this iPhone app runs in a window of iPhone size in the middle of the screen, and the app's
    /// frame is that window's size while the screenshot is the whole screen. The screenshot's image
    /// carries the screen's scale, so its size is in points.
    @MainActor
    static func screenWidth(_ shot: XCUIScreenshot) -> CGFloat {
        if shot.image.scale > 1 { return shot.image.size.width }
        return XCUIApplication(bundleIdentifier: "com.apple.springboard").frame.width
    }

    /// The app's window in screen points: the whole screen on an iPhone, the iPhone-size window in the
    /// middle of the screen on an iPad.
    @MainActor
    static func window(_ app: XCUIApplication) -> CGRect {
        let window = app.windows.firstMatch
        return window.exists && !window.frame.isEmpty ? window.frame : app.frame
    }

    /// `image` cut to `rect` (points, from the top left), when the screenshot has a CGImage.
    static func crop(_ image: UIImage, to rect: CGRect, screenWidth: CGFloat) -> UIImage {
        guard let cg = image.cgImage, screenWidth > 0 else { return image }
        let scale = CGFloat(cg.width) / screenWidth
        let pixels = CGRect(x: rect.minX * scale, y: max(0, rect.minY * scale), width: rect.width * scale, height: rect.height * scale)
            .integral.intersection(CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        guard !pixels.isEmpty, let cut = cg.cropping(to: pixels) else { return image }
        return UIImage(cgImage: cut)
    }

    private func waitFor(_ timeout: TimeInterval, _ condition: @escaping () -> Bool) -> Bool {
        let predicate = NSPredicate { _, _ in condition() }
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: nil)], timeout: timeout) == .completed
    }

    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter().wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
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
}
