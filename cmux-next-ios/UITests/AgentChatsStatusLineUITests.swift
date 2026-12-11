import XCTest

/// The Agent Chats list's status line ("Updating…", "Reconnecting to your Mac…", "Can't reach your Mac.
/// Showing chats from earlier.") over the rows held, on the gallery's status scenarios
/// (`-cmux-mobile-paged-screen agentchats:refreshing|reconnecting|offline`, AgentChatsGallery.swift),
/// with the search field idle and with words typed in it, in light and dark.
///
/// Aziz, 2026-12-04: "on agent chats search the reconnecting and failure banners are too far from the
/// search bar, the gap is too large. in some cases the list container turns into a square from the top".
/// The line was the first row of the rows' section, with a clear background: it sat a row's height
/// under the search field, and the inset group's rounded top was that clear row's, so the first chat
/// started with square corners. Then a section header; since Aziz, 2026-12-05 ("we already have a
/// toast in the app that's also used in chief and says "Reconnecting", so we should use that same
/// toast as well when updating is happening") the app's one top toast, which takes its own room over
/// the list. "Updating…" has nothing to tap: it waits the shared 10 s bound, and a quick read shows
/// nothing. Each case checks, on the screenshot:
/// - the toast's top is at most ``maxFieldGap`` under the search field's bottom, never over it;
/// - the group starts under the toast (it covers no chat), at most ``maxLineGap`` under it;
/// - the group's top corners are rounded: one point under its top edge, its left and right edges are
///   inset from where they are lower down.
/// Each case attaches a named screenshot (`status-<state>-<field>-<look>`) and its numbers
/// (`status-<state>-<field>-<look>-measure`, also printed as an `AGENTCHATS-STATUS` line).
final class AgentChatsStatusLineUITests: XCTestCase {
    /// The toast's 8 pt margin under the search field, with room to spare (the row's was ~60 pt).
    static let maxFieldGap: CGFloat = 36
    /// The toast's bottom margin and the inset group's own top spacing.
    static let maxLineGap: CGFloat = 48
    /// How long after the launch "Updating…" must still be absent: it waits 10 s
    /// (`QuietStatusGate.threshold`) from the read's start, which is after the launch.
    static let updatingQuietFor: TimeInterval = 8.5
    /// How far in a rounded corner's edge is one point under the top, at the least (a 10 pt radius
    /// gives 5.6 pt, iOS 26's larger radius more; a square corner 0).
    static let minCornerInset: CGFloat = 3

    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor func testStatusLineSitsUnderTheSearchFieldLight() { statusLines("light") }
    @MainActor func testStatusLineSitsUnderTheSearchFieldDark() { statusLines("dark") }

    /// The list with no status line (`plain`: the newest page answers) keeps the same rounded group,
    /// under the search field (the rows' explicit section changes nothing there).
    @MainActor func testPlainListKeepsItsRoundedGroupLight() { plainList("light") }
    @MainActor func testPlainListKeepsItsRoundedGroupDark() { plainList("dark") }

    /// The failures that are not a line, for the review's frames (no measure): the Mac refuses the
    /// newest page over the rows held (`refreshfail`, the list's alert), and none held while the Mac
    /// stays unreachable (`offlinenone`, the page's words in place of the list).
    @MainActor func testFailureFramesLight() { failureFrames("light") }
    @MainActor func testFailureFramesDark() { failureFrames("dark") }

    // MARK: Cases

    private struct Case {
        let scenario: String
        let state: String
        /// Words the line says (it is found by them, whatever its id).
        let words: String
    }

    private let cases = [
        Case(scenario: "refreshing", state: "updating", words: "Updating"),
        Case(scenario: "reconnecting", state: "reconnecting", words: "Reconnecting to your Mac"),
        Case(scenario: "offline", state: "stale", words: "from earlier"),
    ]

    /// The toast's accessibility identifiers (`AgentChatsList.statusToast`).
    private let ids = [
        "updating": "agentChats.updating", "reconnecting": "agentChats.reconnecting", "stale": "agentChats.stale",
    ]

    @MainActor
    private func statusLines(_ look: String) {
        for item in cases {
            for typed in [nil, "Fix"] as [String?] {
                let launched = Date()
                let app = open(item.scenario, look)
                XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 15), "\(item.state): no search field")
                if let typed { type(app, typed) }
                let line = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", item.words)).firstMatch
                let name = "status-\(item.state)-\(typed == nil ? "idle" : "typed")-\(look)"
                let quiet = Self.updatingQuietFor - Date().timeIntervalSince(launched)
                if item.state == "updating", quiet > 0.5 {
                    // Nothing to tap: no line while the read is quick (QuietStatusGate.threshold, 10 s).
                    XCTAssertFalse(line.waitForExistence(timeout: quiet), "\(name): Updating… showed before 10 s")
                }
                guard line.waitForExistence(timeout: 30) else {
                    XCTFail("\(name): the line \"\(item.words)\" never showed")
                    attach(app.screenshot(), "\(name)-missing")
                    app.terminate()
                    continue
                }
                // Let the list's own animation finish before the frame.
                settle(1.0)
                // The app's one top toast (`cmuxMobileBanner`), never the rows' section header.
                XCTAssertTrue(app.descendants(matching: .any)[ids[item.state] ?? ""].exists, "\(name): not the top toast")
                check(app, line: line, name: name)
                app.terminate()
            }
        }
    }

    @MainActor
    private func plainList(_ look: String) {
        for typed in [nil, "Fix"] as [String?] {
            let app = open("plain", look)
            let first = app.descendants(matching: .any)["agentChats.row.chat-0"]
            XCTAssertTrue(first.waitForExistence(timeout: 15), "no chats")
            // The rows held show at once; the newest page lands 0.6 s later, well within the 10 s
            // "Updating…" waits: nothing says it (it flashed for 0.6 s as the rows' header before).
            let updating = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", "Updating")).firstMatch
            if typed == nil {
                XCTAssertFalse(updating.waitForExistence(timeout: 12), "a quick read said Updating…")
            }
            XCTAssertFalse(updating.exists, "the newest page never landed")
            if let typed { type(app, typed) }
            settle(1.0)
            let name = "status-none-\(typed == nil ? "idle" : "typed")-\(look)"
            let field = app.searchFields.firstMatch
            let shot = app.screenshot()
            attach(shot, name)
            let pixels = Pixels(shot)
            guard let group = pixels.groupTop(below: field.frame.maxY + 1, midX: app.frame.midX) else {
                XCTFail("\(name): no group under the search field")
                app.terminate()
                continue
            }
            let corners = pixels.cornerInsets(top: group)
            note(name, "field=\(f(field.frame.maxY)) group=\(f(group)) groupGap=\(f(group - field.frame.maxY)) "
                 + "corners=\(f(corners.left)),\(f(corners.right))")
            XCTAssertGreaterThanOrEqual(corners.left, Self.minCornerInset, "\(name): the group's top-left corner is square")
            XCTAssertGreaterThanOrEqual(corners.right, Self.minCornerInset, "\(name): the group's top-right corner is square")
            app.terminate()
        }
    }

    @MainActor
    private func failureFrames(_ look: String) {
        var app = open("refreshfail", look)
        let alert = app.alerts.firstMatch
        if alert.waitForExistence(timeout: 15) {
            settle(0.6)
            attach(app.screenshot(), "status-refreshfail-alert-\(look)")
            alert.buttons.firstMatch.tap()
            settle(0.6)
            attach(app.screenshot(), "status-refreshfail-after-\(look)")
        } else {
            XCTFail("refreshfail: no alert")
        }
        app.terminate()

        app = open("offlinenone", look)
        let failed = app.descendants(matching: .any)["agentChats.failed"]
        if failed.waitForExistence(timeout: 30) {
            settle(0.6)
            attach(app.screenshot(), "status-offlinenone-\(look)")
        } else {
            XCTFail("offlinenone: no failure page")
            attach(app.screenshot(), "status-offlinenone-\(look)-missing")
        }
        app.terminate()
    }

    /// The gaps and corners of one case, on one screenshot.
    @MainActor
    private func check(_ app: XCUIApplication, line: XCUIElement, name: String) {
        let field = app.searchFields.firstMatch
        let shot = app.screenshot()
        attach(shot, name)
        let fieldGap = line.frame.minY - field.frame.maxY
        let pixels = Pixels(shot)
        // Past the toast's own bottom margin (8 pt) and its glass's soft edge.
        guard let group = pixels.groupTop(below: line.frame.maxY + 10, midX: app.frame.midX) else {
            XCTFail("\(name): no group under the line")
            return
        }
        let lineGap = group - line.frame.maxY
        let corners = pixels.cornerInsets(top: group)
        note(name, "field=\(f(field.frame.maxY)) line=\(f(line.frame.minY))-\(f(line.frame.maxY)) group=\(f(group)) "
             + "fieldGap=\(f(fieldGap)) lineGap=\(f(lineGap)) corners=\(f(corners.left)),\(f(corners.right))")
        XCTAssertGreaterThanOrEqual(fieldGap, -1, "\(name): the line is over the search field")
        XCTAssertGreaterThanOrEqual(lineGap, 0, "\(name): the line covers the group")
        XCTAssertLessThanOrEqual(fieldGap, Self.maxFieldGap, "\(name): the line is \(f(fieldGap)) pt under the search field")
        XCTAssertLessThanOrEqual(lineGap, Self.maxLineGap, "\(name): the group starts \(f(lineGap)) pt under the line")
        XCTAssertGreaterThanOrEqual(corners.left, Self.minCornerInset, "\(name): the group's top-left corner is square")
        XCTAssertGreaterThanOrEqual(corners.right, Self.minCornerInset, "\(name): the group's top-right corner is square")
    }

    // MARK: Helpers

    @MainActor
    private func open(_ scenario: String, _ look: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-cmux-mobile-paged-screen", "agentchats:\(scenario)", "-cmux-mobile-gallery-appearance", look]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        return app
    }

    /// The search field, focused, with `text` typed into it.
    @MainActor
    private func type(_ app: XCUIApplication, _ text: String) {
        let field = app.searchFields.firstMatch
        guard field.waitForExistence(timeout: 10) else { return }
        field.tap()
        field.typeText(text)
    }

    private func settle(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }

    private func f(_ value: CGFloat) -> String { String(format: "%.1f", value) }

    /// One case's numbers, kept with the run (and printed).
    @MainActor
    private func note(_ name: String, _ line: String) {
        print("AGENTCHATS-STATUS \(name) \(line)")
        let attachment = XCTAttachment(string: line)
        attachment.name = "\(name)-measure"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func attach(_ shot: XCUIScreenshot, _ name: String) {
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

/// A screenshot's pixels, read in points: where the inset group's fill starts, against the list's
/// background beside it.
private struct Pixels {
    let data: [UInt8]
    let width: Int
    let height: Int
    let scale: CGFloat

    @MainActor
    init(_ shot: XCUIScreenshot) {
        let image = shot.image
        scale = image.scale
        guard let cg = image.cgImage else {
            data = []
            width = 0
            height = 0
            return
        }
        width = cg.width
        height = cg.height
        var bytes = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
        bytes.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: cg.width, height: cg.height, bitsPerComponent: 8,
                                          bytesPerRow: cg.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        }
        data = bytes
    }

    private func rgb(_ x: Int, _ y: Int) -> (Int, Int, Int) {
        guard x >= 0, y >= 0, x < width, y < height else { return (0, 0, 0) }
        let i = (y * width + x) * 4
        return (Int(data[i]), Int(data[i + 1]), Int(data[i + 2]))
    }

    /// Whether the pixel at `x` differs from the list's background at the screen's left edge on its row.
    private func isFill(_ x: Int, _ y: Int) -> Bool {
        let a = rgb(x, y)
        let b = rgb(Int(3 * scale), y)
        return abs(a.0 - b.0) + abs(a.1 - b.1) + abs(a.2 - b.2) > 20
    }

    /// The group's top edge (points): the first row under `below` whose middle is the group's fill.
    func groupTop(below: CGFloat, midX: CGFloat) -> CGFloat? {
        let x = Int(midX * scale)
        guard let y = (Int(below * scale)..<height).first(where: { isFill(x, $0) }) else { return nil }
        return CGFloat(y) / scale
    }

    /// How far in the group's left and right edges are one point under its top, against 30 points
    /// under it (0 for a square corner).
    func cornerInsets(top: CGFloat) -> (left: CGFloat, right: CGFloat) {
        let near = Int((top + 1) * scale)
        let far = Int((top + 30) * scale)
        let half = width / 2
        func left(_ y: Int) -> Int { (0..<half).first { isFill($0, y) } ?? half }
        func right(_ y: Int) -> Int { (half..<width).reversed().first { isFill($0, y) } ?? half }
        return (CGFloat(left(near) - left(far)) / scale, CGFloat(right(far) - right(near)) / scale)
    }
}
