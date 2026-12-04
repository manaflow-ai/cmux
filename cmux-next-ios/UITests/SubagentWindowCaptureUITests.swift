import XCTest

/// A 2,000-item finished subagent's transcript (the list rig, `CMUX_MOBILE_LIST_SCREEN=subagent`,
/// ListStressChatScreens), captured the same way on any build: as it opens, at its end, read back
/// from the end through held drags, and at its start. With the subagent window (#74279) the oldest
/// items wait on this run's disk and come back a page at a time as the reader scrolls up; without it
/// every item is in memory. The stills are named `uistate~~subagent-window~~<state>~~<look>`.
///
/// This suite is the UX parity gate's (`shots ux-parity=SubagentWindowCaptureUITests`): stills only,
/// so a base-and-head run fits one fleet step. The reader's shift while older pages come back is
/// measured in SubagentWindowReadBackUITests.
final class SubagentWindowCaptureUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase
    static let group = "subagent-window"
    static let items = 2000

    static func rig(count: Int = items, streams: Bool = false) -> [String: String] {
        var env = ["CMUX_MOBILE_LIST_SCREEN": "subagent", "CMUX_MOBILE_LIST_COUNT": "\(count)",
                   "CMUX_MOBILE_LIST_PASSES": "0", "CMUX_MOBILE_LIST_SETTLE": "0"]
        // Running: a token every 20 ms and a tool call every 500 ms while the reader reads back.
        if streams { env["CMUX_MOBILE_LIST_STREAM"] = "1" }
        return env
    }

    /// The largest accessibility text size.
    static let largestText = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]

    @MainActor
    static func opened(_ app: XCUIApplication) -> String? {
        C.wait(app.navigationBars["WireGuard dialer"], "the transcript", timeout: 60)
    }

    @MainActor
    static func footer(_ app: XCUIApplication) -> XCUIElement {
        app.staticTexts["chat.subagent.footer"].firstMatch
    }

    @MainActor
    static func pill(_ app: XCUIApplication) -> XCUIElement {
        app.staticTexts["Subagent of Rig chat"].firstMatch
    }

    @MainActor
    static func onScreen(_ app: XCUIApplication, _ element: XCUIElement) -> Bool {
        guard element.exists else { return false }
        let frame = element.frame
        return !frame.isEmpty && app.windows.firstMatch.frame.contains(frame)
    }

    /// The message rows on screen ("Step N: ..."), by label.
    @MainActor
    static func steps(_ app: XCUIApplication) -> [String: CGRect] {
        RowFrames.read(app.windows.firstMatch) { $0.label.hasPrefix("Step ") ? $0.label : nil }
    }

    @MainActor
    static func settledSteps(_ app: XCUIApplication) -> [String: CGRect] {
        RowFrames.settled(app.windows.firstMatch, timeout: 8) { $0.label.hasPrefix("Step ") ? $0.label : nil }
    }

    /// The item number in a "Step N: ..." label.
    static func number(_ label: String) -> Int? {
        let digits = label.dropFirst(5).prefix { $0.isNumber }
        return Int(digits)
    }

    /// Fast swipes until the end's footer is on screen, then one more, then rest. The footer shows
    /// while the list is still up to ~55 pt short of its end, where a fling that runs out of speed
    /// can stop (Pro Max, base side, 2026-12-04: 23 pt short); the last fling lands on the end.
    @MainActor
    static func toEnd(_ app: XCUIApplication) -> String? {
        for _ in 0..<200 where !onScreen(app, footer(app)) { app.swipeUp(velocity: .fast) }
        guard onScreen(app, footer(app)) else { return "the footer never showed" }
        app.swipeUp(velocity: .fast)
        _ = settledSteps(app)
        C.pause(1.5)
        return nil
    }

    /// Held drags up from the end, `count` of them, 400 pt each: the same offset on any build
    /// whose rows have the same heights.
    @MainActor
    static func readBack(_ app: XCUIApplication, count: Int) -> String? {
        let root = app.windows.firstMatch
        for _ in 0..<count { RowFrames.drag(root, by: 400) }
        _ = settledSteps(app)
        C.pause(1.5)
        return nil
    }

    /// Fast swipes down until the parent pill (the transcript's first row) is on screen, then one
    /// more, so the list rests on its start (as `toEnd`).
    @MainActor
    static func toStart(_ app: XCUIApplication) -> String? {
        for _ in 0..<300 where !onScreen(app, pill(app)) {
            app.swipeDown(velocity: .fast)
            if !pill(app).exists { C.pause(0.3) }
        }
        guard onScreen(app, pill(app)) else { return "the parent pill never showed" }
        app.swipeDown(velocity: .fast)
        _ = settledSteps(app)
        C.pause(1.5)
        return nil
    }

    @MainActor
    func testSubagentWindowStates() {
        let g = Self.group
        capture([
            Scene(group: g, id: "open", env: Self.rig(), settle: 1) { app in
                C.steps([{ Self.opened(app) }, { _ = Self.settledSteps(app); C.pause(1.5); return nil }])
            },
            Scene(group: g, id: "end", env: Self.rig(), settle: 1) { app in
                C.steps([{ Self.opened(app) }, { Self.toEnd(app) }])
            },
            Scene(group: g, id: "read-back-20", env: Self.rig(), settle: 1) { app in
                C.steps([{ Self.opened(app) }, { Self.toEnd(app) }, { Self.readBack(app, count: 20) }])
            },
            Scene(group: g, id: "read-back-60", env: Self.rig(), settle: 1) { app in
                C.steps([{ Self.opened(app) }, { Self.toEnd(app) }, { Self.readBack(app, count: 60) }])
            },
            Scene(group: g, id: "start", env: Self.rig(), settle: 1) { app in
                C.steps([{ Self.opened(app) }, { Self.toStart(app) }])
            },
            // Under the window's 300 items: nothing goes to disk, the transcript is the same on any build.
            Scene(group: g, id: "small-250-end", env: Self.rig(count: 250), settle: 1) { app in
                C.steps([{ Self.opened(app) }, { Self.toEnd(app) }])
            },
            // The largest text size: rows several times taller, so a page back covers more screens.
            Scene(group: g, id: "read-back-20-ax", args: Self.largestText, env: Self.rig(), settle: 1) { app in
                C.steps([{ Self.opened(app) }, { Self.toEnd(app) }, { Self.readBack(app, count: 20) }])
            },
        ])
    }
}
