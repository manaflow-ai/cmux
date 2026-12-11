import XCTest

/// Horizontal tabs list every tab of the workspace, not just the active pane's (Aziz, 2026-12-04:
/// "make sure horizontal tabs cover every tab in a workspace rather than every tab in a pane").
/// The same nine tabs laid out in one, two and three panes (`CMUX_MOBILE_MOCK_STRIP_PANES`), with
/// the quick slide off (the strip alone at the top) and as the dock, light and dark. In each: the
/// row holds all nine tabs and New Tab in the workspace's order; a swipe off the first pane's last
/// tab lands on the next pane's first; a tap on a chip of another pane opens that tab in its pane
/// (the strip's value names the active tab's pane); and in the dock, a hold slid onto the last
/// pane's last tab lands there. The device is the fleet step's (`device=`).
final class StripPanesMatrixUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor func testPanes1OffLight() throws { try run(panes: 1, quickSlide: "off", appearance: "light") }
    @MainActor func testPanes1OffDark() throws { try run(panes: 1, quickSlide: "off", appearance: "dark") }
    @MainActor func testPanes1DockLight() throws { try run(panes: 1, quickSlide: "dock", appearance: "light") }
    @MainActor func testPanes1DockDark() throws { try run(panes: 1, quickSlide: "dock", appearance: "dark") }
    @MainActor func testPanes2OffLight() throws { try run(panes: 2, quickSlide: "off", appearance: "light") }
    @MainActor func testPanes2OffDark() throws { try run(panes: 2, quickSlide: "off", appearance: "dark") }
    @MainActor func testPanes2DockLight() throws { try run(panes: 2, quickSlide: "dock", appearance: "light") }
    @MainActor func testPanes2DockDark() throws { try run(panes: 2, quickSlide: "dock", appearance: "dark") }
    @MainActor func testPanes3OffLight() throws { try run(panes: 3, quickSlide: "off", appearance: "light") }
    @MainActor func testPanes3OffDark() throws { try run(panes: 3, quickSlide: "off", appearance: "dark") }
    @MainActor func testPanes3DockLight() throws { try run(panes: 3, quickSlide: "dock", appearance: "light") }
    @MainActor func testPanes3DockDark() throws { try run(panes: 3, quickSlide: "dock", appearance: "dark") }

    /// The workspace's nine tabs in its order, whatever the panes.
    private static let order = ["t-strip-wellbeing", "t-strip-ho", "t-strip-greeting", "t-strip-zsh", "t-strip-docs",
                                "t-strip-long", "t-strip-solo", "t-strip-tests", "t-strip-git"]

    /// The pane each tab is in, for `panes` panes: the first six tabs, then server, then tests and git.
    private static func pane(of id: String, panes: Int) -> String {
        let i = order.firstIndex(of: id) ?? 0
        switch panes {
        case 1: return "pane-1"
        case 2: return i < 6 ? "pane-1" : "pane-2"
        default: return i < 6 ? "pane-1" : i == 6 ? "pane-2" : "pane-3"
        }
    }

    @MainActor
    private func run(panes n: Int, quickSlide q: String, appearance a: String) throws {
        let name = "p\(n)-\(q)-\(a)"
        let app = open(panes: n, quickSlide: q, appearance: a)
        let strip = app.descendants(matching: .any)["tabs.strip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 15), "strip\n\(app.debugDescription)")
        pause(1.0)
        print("CMUX_MATRIX \(name) rest \(strip.value as? String ?? "-")")
        shot(app, "\(name)-1-rest")

        // Every tab of the workspace, in its order, and New Tab.
        XCTAssertEqual(rowCount(strip), 10, "\(name): nine tabs of \(n) pane(s) and New Tab: \(strip.value ?? "-")")
        let drawn = chipIDs(app)
        XCTAssertEqual(drawn.first, Self.order[0], "\(name): the row starts at the workspace's first tab: \(drawn)")
        XCTAssertTrue(isRun(drawn, of: Self.order), "\(name): the drawn chips \(drawn) are a run of \(Self.order)")
        assertActive(app, strip, "t-strip-wellbeing", panes: n, name)

        // Swipe through the first pane, then off its last tab onto the next tab of the workspace.
        let center = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY))
        for id in Self.order[1...6] {
            fling(center)
            pause(0.9)
            assertActive(app, strip, id, panes: n, "\(name): a swipe pages one tab")
        }
        print("CMUX_MATRIX \(name) swiped \(strip.value as? String ?? "-")")
        shot(app, "\(name)-2-swiped-to-server")

        // A tap on a chip to the right (the last pane's), then on one to the left (the first pane's).
        tapChip(app, "t-strip-tests")
        pause(1.0)
        print("CMUX_MATRIX \(name) tapped-tests \(strip.value as? String ?? "-")")
        shot(app, "\(name)-3-tapped-tests")
        assertActive(app, strip, "t-strip-tests", panes: n, "\(name): a tapped chip opens its tab")
        tapChip(app, "t-strip-solo")
        pause(1.0)
        tapChip(app, "t-strip-long")
        pause(1.0)
        print("CMUX_MATRIX \(name) tapped-long \(strip.value as? String ?? "-")")
        shot(app, "\(name)-4-tapped-back-to-first-pane")
        assertActive(app, strip, "t-strip-long", panes: n, "\(name): a tapped chip to the left opens its tab")

        guard q == "dock" else { return }
        // The dock: hold the strip, slide onto the last tab (git), lift.
        let entries: CGFloat = 10
        let cell = (app.frame.width - 32) / entries
        let x = 16 + (8 + 0.5) * cell
        let origin = app.coordinate(withNormalizedOffset: .zero)
        print("CMUX_MATRIX \(name) dock-hold t=\(String(format: "%.3f", Date().timeIntervalSince1970))")
        center.press(forDuration: 0.7, thenDragTo: origin.withOffset(CGVector(dx: x, dy: strip.frame.midY)),
                     withVelocity: 400, thenHoldForDuration: 1.0)
        pause(1.2)
        print("CMUX_MATRIX \(name) dock-landed \(strip.value as? String ?? "-")")
        shot(app, "\(name)-5-dock-to-git")
        assertActive(app, strip, "t-strip-git", panes: n, "\(name): the dock lands on the last pane's last tab")
    }

    // MARK: Helpers

    @MainActor
    private func open(panes: Int, quickSlide: String, appearance: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP_PANES"] = "\(panes)"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", appearance,
                                "-cmuxMobile.settings.horizontalTabs", "<true/>",
                                "-devswitch.tabs.quickSlide", quickSlide]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        row.tap()
        _ = app.descendants(matching: .any)["workspace.ws-strip"].waitForExistence(timeout: 15)
        return app
    }

    /// The active chip is `id`, and the strip says its tab is in the pane the layout puts it in.
    @MainActor
    private func assertActive(_ app: XCUIApplication, _ strip: XCUIElement, _ id: String, panes: Int, _ message: String) {
        let active = chips(app).first { $0.isSelected }?.identifier.replacingOccurrences(of: "tabs.strip.chip.", with: "")
        XCTAssertEqual(active, id, message)
        let value = strip.value as? String ?? ""
        let pane = Self.pane(of: id, panes: panes)
        XCTAssertTrue(value.contains("; in \(pane)"), "\(message): \(id) is in \(pane): \(value)")
    }

    /// A quick flick left: one page on.
    private func fling(_ center: XCUICoordinate) {
        center.press(forDuration: 0.02, thenDragTo: center.withOffset(CGVector(dx: -120, dy: 0)),
                     withVelocity: 2000, thenHoldForDuration: 0)
    }

    /// Taps chip `id` where it shows, its visible part (it may sit partly under the strip's fade).
    @MainActor
    private func tapChip(_ app: XCUIApplication, _ id: String) {
        let element = app.descendants(matching: .any).matching(identifier: "tabs.strip.chip.\(id)").firstMatch
        guard element.waitForExistence(timeout: 3) else { return XCTFail("chip \(id) missing") }
        let f = liveFrame(app, id) ?? element.frame
        var x = f.midX > app.frame.midX ? f.minX + min(24, f.width * 0.3) : f.maxX - min(24, f.width * 0.3)
        // Right of the middle a chip shows left of the New Tab chip, held at the strip's trailing
        // edge (`PagedTabStrip.newTabPeek`); from 12 pt into the New Tab chip, a tap is New Tab's.
        let newTab = app.descendants(matching: .any)["tabs.strip.new"]
        if f.midX > app.frame.midX, newTab.exists { x = min(x, newTab.frame.minX + 8) }
        print("CMUX_MATRIX_TAP \(id) live=\(f) own=\(element.frame)")
        // Kept in the evidence (the runner's stdout is not): where each tap went, and why.
        let note = XCTAttachment(string: "tap \(id) at x \(Int(x)) y \(Int(f.midY)); live \(f); own \(element.frame); "
                                 + "strip \(app.descendants(matching: .any)["tabs.strip"].value as? String ?? "-")")
        note.name = "tap-\(id)"
        note.lifetime = .keepAlways
        add(note)
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: f.midY)).tap()
    }

    /// A snapshot's chips agree with each other: each chip's value says where it sits from the
    /// current tab ("Current tab", "2 to the right"), the values are all different, and the chips'
    /// frames run in that order, a gap apart. iOS 27.2 refreshes a chip's frame with its
    /// attributes, one chip at a time after a page turn, so a snapshot between two refreshes can
    /// hold one chip's new frame beside another's old one (r10, 2026-12-04: a tap on the next
    /// chip but one hit the chip after it).
    @MainActor
    private func agree(_ chips: [XCUIElementSnapshot]) -> Bool {
        func step(_ s: XCUIElementSnapshot) -> Int? {
            guard let v = s.value as? String else { return nil }
            if v == "Current tab" { return 0 }
            let parts = v.split(separator: " ")
            guard parts.count == 4, let n = Int(parts[0]) else { return nil }
            return parts[3] == "left" ? -n : n
        }
        let steps = chips.map(step)
        guard !chips.isEmpty, steps.allSatisfy({ $0 != nil }) else { return false }
        let known = steps.compactMap { $0 }
        guard Set(known).count == known.count, known.contains(0) else { return false }
        // In step order, each chip starts after the one before ends, a gap (or a pane's wider gap)
        // apart: a chip still at its old frame overlaps its neighbor or leaves a chip-wide hole.
        let ordered = zip(chips, known).sorted { $0.1 < $1.1 }.map { $0.0.frame }
        return zip(ordered, ordered.dropFirst()).allSatisfy { a, b in (-1...40).contains(b.minX - a.maxX) }
    }

    /// Where chip `id` is on screen now, the row resting with its active chip in the middle. iOS
    /// 27.2 can leave the chips' accessibility frames where the row rested before, all of them by
    /// the same amount: a chip is as far from the middle as its frame is from the active chip's.
    @MainActor
    private func liveFrame(_ app: XCUIApplication, _ id: String) -> CGRect? {
        let strip = app.descendants(matching: .any)["tabs.strip"]
        let deadline = Date().addingTimeInterval(2)
        while !(strip.value as? String ?? "").contains("centered"), Date() < deadline { pause(0.2) }
        guard (strip.value as? String ?? "").contains("centered") else { return nil }
        var snap = chips(app)
        while !agree(snap), Date() < deadline.addingTimeInterval(2) {
            pause(0.2)
            snap = chips(app)
        }
        var frame: CGRect?, active: CGRect?
        for c in snap {
            if c.identifier == "tabs.strip.chip.\(id)" { frame = c.frame }
            if c.isSelected { active = c.frame }
        }
        guard let frame, let active else { return nil }
        return frame.offsetBy(dx: app.frame.midX - active.midX, dy: 0)
    }

    /// The chips drawn now, whatever their element type (the active chip carries its tab's menu, and
    /// iOS 27.2 can type it a pop-up button where a query for buttons fails its snapshot), read from
    /// one snapshot of the strip so a chip drawn in or out between two reads cannot fail the test.
    @MainActor
    private func chips(_ app: XCUIApplication) -> [XCUIElementSnapshot] {
        guard let root = try? app.descendants(matching: .any)["tabs.strip"].snapshot() else { return [] }
        var found: [XCUIElementSnapshot] = []
        func walk(_ node: XCUIElementSnapshot) {
            if node.identifier.hasPrefix("tabs.strip.chip.") { found.append(node) }
            node.children.forEach(walk)
        }
        walk(root)
        return found
    }

    @MainActor
    private func chipIDs(_ app: XCUIApplication) -> [String] {
        chips(app).map { $0.identifier.replacingOccurrences(of: "tabs.strip.chip.", with: "") }
    }

    private func isRun(_ ids: [String], of row: [String]) -> Bool {
        guard !ids.isEmpty, ids.count <= row.count else { return false }
        return (0...(row.count - ids.count)).contains { Array(row[$0..<($0 + ids.count)]) == ids }
    }

    /// How many chips the row has (New Tab included), from the strip's value ("... 3 of 10; ...").
    private func rowCount(_ strip: XCUIElement) -> Int? {
        let value = strip.value as? String ?? ""
        guard let range = value.range(of: #" of (\d+)"#, options: .regularExpression) else { return nil }
        return Int(value[range].dropFirst(4))
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        print("CMUX_MATRIX_SHOT \(name) t=\(String(format: "%.3f", Date().timeIntervalSince1970))")
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = "matrix-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }
}
