import XCTest

/// Before and after of every screen whose top or bottom scroll edge became the system's own (Aziz,
/// 2026-12-05: "replace each with the real native API-backed scroll edge effect"), for the UX parity
/// step (`verify/ux-parity/README.md`): each scene is one screen scrolled to its top, its middle or its
/// bottom, captured in light and dark as `uistate~~native-scroll-edge~~<screen>-<place>~~<look>`.
///
///     cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref HEAD_SHA \
///       --arg shots --arg ux-parity=NativeScrollEdgeChatParityUITests --arg base=BASE_SHA [--arg device=iPhone,16e]
///
/// The scenes are split over four suites (`NativeScrollEdgeChatParityUITests`,
/// `NativeScrollEdgeComposerParityUITests`, `NativeScrollEdgeWorkspaceParityUITests`,
/// `NativeScrollEdgeScreensParityUITests`), one step each: all 27 scenes in one step run past the
/// controller's limit for a simulator step.
///
/// The step fails these states on purpose (the edge is what changed); its before/after/diff stills are
/// the evidence. Scrolls are held drags of fixed lengths, so both apps land on the same rows.
class NativeScrollEdgeParityUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase
    static let group = "native-scroll-edge"

    // MARK: Reach

    /// A held drag over the middle of the screen: positive reads up (toward older rows or the top).
    @MainActor
    static func drag(_ app: XCUIApplication, by points: CGFloat, at x: CGFloat = 0.5) {
        let height = max(app.frame.height, 1)
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.5))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.5 + points / height))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.3)
    }

    /// Fixed drags, then a rest for the indicator to fade.
    @MainActor
    static func scroll(_ app: XCUIApplication, _ drags: [CGFloat], at x: CGFloat = 0.5) -> String? {
        for points in drags { drag(app, by: points, at: x) }
        pause(2)
        return nil
    }

    /// The three places of a list: as it opens, three held drags in, and run to the far end.
    enum Place: String, CaseIterable { case top, middle, bottom }

    /// The drags from where a screen opens to `place`. `opensAtEnd`: the screen opens on its newest row
    /// (a chat), so its bottom is where it opens and its top is up the history.
    static func drags(to place: Place, opensAtEnd: Bool) -> [CGFloat] {
        switch (place, opensAtEnd) {
        case (.top, false), (.bottom, true): return []
        case (.middle, false): return [-280, -280]
        case (.middle, true): return [280, 280]
        case (.bottom, false): return Array(repeating: -700, count: 8)
        case (.top, true): return Array(repeating: 700, count: 8)
        }
    }

    static var tabsLabel: NSPredicate { NSPredicate(format: "label ==[c] 'Tabs'") }

    /// The mock workspace's strip of tabs, opened on its first tab (the agent chat).
    @MainActor
    static func openWorkspace(_ app: XCUIApplication) -> String? {
        C.steps([
            { C.wait(app.buttons["MobileWorkspaceRow-ws-strip"], "workspace row", timeout: 40) },
            { C.tap(app.buttons["MobileWorkspaceRow-ws-strip"], "workspace row") },
            { C.wait(app.buttons.matching(tabsLabel).firstMatch, "Tabs", timeout: 20) },
            { C.pause(2.5); return nil },
        ])
    }

    /// From a workspace, the tab whose grid card starts with `title`.
    @MainActor
    static func openTab(_ app: XCUIApplication, _ title: String) -> String? {
        C.steps([
            { C.tap(app.buttons.matching(tabsLabel).firstMatch, "Tabs") },
            { C.wait(app.staticTexts["workspace.grid.title"], "the grid", timeout: 10) },
            { C.pause(1.5); return nil },
            { C.tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND label ENDSWITH ', tab'", title)).firstMatch,
                    "\(title)'s card") },
            { _ = app.staticTexts["workspace.grid.title"].waitForNonExistence(timeout: 5); C.pause(2); return nil },
        ])
    }

    /// Fills the terminal with 200 rows of scrollback (the mock shell's `historywindow`).
    @MainActor
    static func fillTerminal(_ app: XCUIApplication) -> String? {
        let key = app.buttons["terminal.key.keyboard"]
        return C.steps([
            { C.tap(key, "the terminal's keyboard key") },
            { C.wait(app.keyboards.firstMatch, "the keyboard", timeout: 5) },
            { app.typeText("historywindow 200 1 0"); return C.tap(app.buttons["terminal.composer.send"], "send") },
            { C.pause(1.5); return C.tap(key, "the terminal's keyboard key") },
            { C.pause(1.5); return nil },
        ])
    }

    // MARK: Scenes

    /// The agent chat's composer: its field, or the collapsed composer it opens as.
    @MainActor
    static func composer(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier IN %@",
            ["chat.composer.field", "agentChat.composer.collapsed"])).firstMatch
    }

    static let workspace = ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                            "-cmuxMobile.settings.horizontalTabs", "<true/>", "-devswitch.shell.toolbarPlacement", "top"]
    static let strip = ["CMUX_MOBILE_MOCK_STRIP": "1"]

    /// One scene per place of a screen.
    static func places(_ screen: String, args: [String], env: [String: String] = [:], settle: Double = 4,
                       opensAtEnd: Bool, x: CGFloat = 0.5,
                       reach: @escaping @MainActor (XCUIApplication) -> String?) -> [Scene] {
        Place.allCases.map { place in
            Scene(group: group, id: "\(screen)-\(place.rawValue)", args: args, env: env, settle: settle) { app in
                C.steps([{ reach(app) }, { scroll(app, drags(to: place, opensAtEnd: opensAtEnd), at: x) }])
            }
        }
    }

    // MARK: Scenes by suite

    /// The agent chat in the workspace.
    static var chatScenes: [Scene] {
        var scenes: [Scene] = []
        // The workspace agent chat under TabsKit's top bar, and its composer at the bottom.
        scenes += places("agent-chat", args: workspace, env: strip, opensAtEnd: true) { app in
            openWorkspace(app)
        }
        return scenes
    }

    /// The agent chat with its composer, on its own page and as a tab.
    static var composerScenes: [Scene] {
        var scenes: [Scene] = []
        // The agent chat with its composer (the bottom edge under the dock) on its own page and as a tab.
        scenes += places("chat-composer", args: ["-cmux-mobile-demo", "kbd-chat"], settle: 6, opensAtEnd: true) { app in
            C.wait(composer(app), "the composer", timeout: 30)
        }
        scenes += places("tab-composer", args: ["-cmux-mobile-demo", "kbd-tab"], settle: 6, opensAtEnd: true) { app in
            C.wait(composer(app), "the composer", timeout: 30)
        }
        return scenes
    }

    /// The terminal, the tab grid and Chief.
    static var workspaceScenes: [Scene] {
        var scenes: [Scene] = []
        // The terminal: status bar and TabsKit's bar at the top, the composer card at the bottom.
        scenes += places("terminal", args: workspace, env: strip, opensAtEnd: true) { app in
            C.steps([{ openWorkspace(app) }, { openTab(app, "zsh") }, { fillTerminal(app) }])
        }
        // The tab grid's bars.
        scenes += places("tab-grid", args: workspace,
                         env: strip.merging(["CMUX_MOBILE_MOCK_STRIP_TABS": "60"]) { $1 }, opensAtEnd: false) { app in
            C.steps([
                { openWorkspace(app) },
                { C.tap(app.buttons.matching(tabsLabel).firstMatch, "Tabs") },
                { C.wait(app.staticTexts["workspace.grid.title"], "the grid", timeout: 10) },
                { C.pause(1.5); return nil },
            ])
        }
        // Chief (the conversation's header and composer).
        scenes += places("chief", args: ["-cmux-mobile-demo", "chief-open", "-cmux-mobile-chief-long-history"],
                         settle: 6, opensAtEnd: true) { _ in nil }
        return scenes
    }

    /// Files and Artifacts, a diff file and a Chief voice call.
    static var screensScenes: [Scene] {
        var scenes: [Scene] = []
        // Files and Artifacts (its chip bar).
        scenes += places("artifacts", args: ["-cmux-mobile-demo", "disclosure-chat"], settle: 6, opensAtEnd: false) { app in
            C.steps([
                { C.tap(app.navigationBars.buttons["More"].firstMatch, "chat More", timeout: 30) },
                { C.tap(C.label(app, contains: "Files and Artifacts"), "Files and Artifacts") },
                { C.pause(2); return nil },
            ])
        }
        // A diff file (its sticky header).
        scenes += places("diff", args: [], env: ["CMUX_MOBILE_LIST_SCREEN": "diff", "CMUX_MOBILE_LIST_COUNT": "6",
                                                 "CMUX_MOBILE_LIST_PASSES": "0"], settle: 8, opensAtEnd: false) { _ in nil }
        // A Chief voice call (its captions between the header and the controls).
        scenes += places("voice-call", args: ["-cmux-mobile-demo", "call-scope", "-devswitch.features.chiefCalls", "on"],
                         env: ["CMUX_MOBILE_CALL_DEMO": "hold"], settle: 6, opensAtEnd: true) { app in
            C.steps([
                { C.tap(app.buttons["chief.settings.call"].firstMatch, "Call Chief") },
                { let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"].firstMatch
                  if allow.waitForExistence(timeout: 4) { allow.tap() }
                  return C.wait(C.any(app, "chief.call"), "call screen", timeout: 10) },
                { C.pause(4); return nil },
            ])
        }
        return scenes
    }
}

/// The agent chat's scenes (`NativeScrollEdgeParityUITests.chatScenes`).
final class NativeScrollEdgeChatParityUITests: NativeScrollEdgeParityUITests {
    @MainActor
    func testNativeScrollEdgeChatStates() { capture(Self.chatScenes) }
}

/// The agent chat's composer scenes (`NativeScrollEdgeParityUITests.composerScenes`).
final class NativeScrollEdgeComposerParityUITests: NativeScrollEdgeParityUITests {
    @MainActor
    func testNativeScrollEdgeComposerStates() { capture(Self.composerScenes) }
}

/// The terminal's, the tab grid's and Chief's scenes.
final class NativeScrollEdgeWorkspaceParityUITests: NativeScrollEdgeParityUITests {
    @MainActor
    func testNativeScrollEdgeWorkspaceStates() { capture(Self.workspaceScenes) }
}

/// Files and Artifacts', the diff file's and the voice call's scenes.
final class NativeScrollEdgeScreensParityUITests: NativeScrollEdgeParityUITests {
    @MainActor
    func testNativeScrollEdgeScreensStates() { capture(Self.screensScenes) }
}
