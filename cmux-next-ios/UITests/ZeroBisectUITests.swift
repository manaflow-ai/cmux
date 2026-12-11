import XCTest

/// Lane U (chat-zero trial branch only, never a PR): the same UI tests under one arm each, in one run.
///
/// An arm names every fix's switch at every launch (its fix value or today's), because the app stores a
/// launch argument's switch (`DevSwitches.storeLaunchArguments`) and a later launch that did not name it
/// would read the earlier arm's value. A bisect class is the original suite's subclass: XCTest runs the
/// inherited tests with the class's arm; the tests a bisect does not need are overridden empty.
enum ZeroBisect {
    /// `ZeroTrial.fixes` at da04b1ee83b9: each fix's switch, today's value and its fix value.
    static let pairs: [(name: String, off: String, on: String)] = [
        ("tabs.stillsOnOpen", "now", "settled"),
        ("chat.cellFit", "content", "cell"),
        ("chat.roomEdge", "snap", "glide"),
        ("chat.streamTail", "now", "ahead"),
        ("chat.streamEnd", "now", "ahead"),
        ("tabs.stillsAtRest", "redraw", "hold"),
        ("workspaces.pageReads", "store", "listed"),
        ("workspaces.scopeRead", "each", "once"),
        ("resources.diskRead", "now", "away"),
        ("chat.openLand", "apart", "resting"),
        ("chat.nativeKinds", "today", "sized"),
        ("chat.editedCard", "late", "reserved"),
        ("chat.openArrival", "land", "rise"),
        ("chat.openEmpty", "rest", "known"),
        ("chat.relayoutHold", "none", "reader"),
        ("chat.readerClamp", "heard", "live"),
        ("tabs.pageInsets", "follow", "placed"),
        ("shell.tabBarApply", "turn", "frame"),
    ]

    /// The fixes that are not the chat list's: the tab page, the tab bar, the Workspaces list, the disk read.
    static let shell: Set<String> = [
        "tabs.stillsOnOpen", "tabs.stillsAtRest", "workspaces.pageReads", "workspaces.scopeRead", "resources.diskRead",
        "tabs.pageInsets", "shell.tabBarApply",
    ]

    /// `off`, `all`, `shell` (the seven above), `chat` (the other eleven), or one fix's name.
    static func fixes(_ arm: String) -> Set<String> {
        let all = Set(pairs.map { $0.name })
        switch arm {
        case "off": return []
        case "all": return all
        case "shell": return shell
        case "chat": return all.subtracting(shell)
        default: return [arm]
        }
    }

    static func arguments(_ arm: String) -> [String] {
        let on = fixes(arm)
        var out = ["-devswitch.zero.fixes", arm == "all" ? "all" : "today"]
        for pair in pairs {
            out += ["-devswitch.\(pair.name)", on.contains(pair.name) ? pair.on : pair.off]
        }
        return out
    }

    /// After a test, whatever ended it: is the app still up, and does it answer? An accessibility query is
    /// answered on the app's main thread, so an app that will not terminate because it hangs does not answer.
    @MainActor static func noteAppAfter(_ name: String, arm: String) {
        let app = XCUIApplication()
        let state = app.state
        var answered = false
        var took = 0.0
        if state != .notRunning {
            let started = Date()
            answered = app.staticTexts["shell.tabbar.probe"].firstMatch.waitForExistence(timeout: 8)
            took = Date().timeIntervalSince(started)
        }
        let line = "CMUX_ZERO_AFTER \(name) arm=\(arm) state=\(state.rawValue) answered=\(answered ? 1 : 0) "
            + String(format: "took=%.2f", took)
        print(line)
        XCTContext.runActivity(named: line) { activity in
            let text = XCTAttachment(string: line)
            text.name = "zero-after-\(name)"
            text.lifetime = .keepAlways
            activity.add(text)
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "zero-after-\(name)-screen"
            shot.lifetime = .keepAlways
            activity.add(shot)
        }
    }
}

// MARK: The keyboard through a page swipe (ContentPagingUITests' two keyboard tests)

class ZBKbdOff: ContentPagingUITests {
    class var arm: String { "off" }

    override func setUp() {
        super.setUp()
        ZeroArm.bisect = ZeroBisect.arguments(type(of: self).arm)
    }

    override func tearDown() {
        ZeroArm.bisect = nil
        super.tearDown()
    }

    @MainActor override func testSwipeBetweenTabsLight() {}
    @MainActor override func testSwipeBetweenTabsDark() {}
    @MainActor override func testSwipeBetweenTabsLargeType() {}
    @MainActor override func testAddressBarPagesLight() {}
    @MainActor override func testAddressBarPagesDark() {}
    @MainActor override func testSwitchOffPagesNothing() {}
}

final class ZBKbdAll: ZBKbdOff { override class var arm: String { "all" } }
final class ZBKbdShell: ZBKbdOff { override class var arm: String { "shell" } }
final class ZBKbdChat: ZBKbdOff { override class var arm: String { "chat" } }
final class ZBKbdStillsOnOpen: ZBKbdOff { override class var arm: String { "tabs.stillsOnOpen" } }
final class ZBKbdStillsAtRest: ZBKbdOff { override class var arm: String { "tabs.stillsAtRest" } }
final class ZBKbdPageReads: ZBKbdOff { override class var arm: String { "workspaces.pageReads" } }
final class ZBKbdScopeRead: ZBKbdOff { override class var arm: String { "workspaces.scopeRead" } }
final class ZBKbdDiskRead: ZBKbdOff { override class var arm: String { "resources.diskRead" } }
final class ZBKbdPageInsets: ZBKbdOff { override class var arm: String { "tabs.pageInsets" } }
final class ZBKbdTabBarApply: ZBKbdOff { override class var arm: String { "shell.tabBarApply" } }

// MARK: An agent card opened from the grid (AgentCardOpenShiftUITests)

class ZBCardOff: AgentCardOpenShiftUITests {
    class var arm: String { "off" }

    override func setUp() {
        super.setUp()
        ZeroArm.bisect = ZeroBisect.arguments(type(of: self).arm)
    }

    override func tearDown() {
        ZeroArm.bisect = nil
        super.tearDown()
    }
}

final class ZBCardAll: ZBCardOff { override class var arm: String { "all" } }
final class ZBCardShell: ZBCardOff { override class var arm: String { "shell" } }
final class ZBCardChat: ZBCardOff { override class var arm: String { "chat" } }
final class ZBCardStillsOnOpen: ZBCardOff { override class var arm: String { "tabs.stillsOnOpen" } }
final class ZBCardStillsAtRest: ZBCardOff { override class var arm: String { "tabs.stillsAtRest" } }
final class ZBCardPageInsets: ZBCardOff { override class var arm: String { "tabs.pageInsets" } }
final class ZBCardTabBarApply: ZBCardOff { override class var arm: String { "shell.tabBarApply" } }
final class ZBCardOpenLand: ZBCardOff { override class var arm: String { "chat.openLand" } }
final class ZBCardOpenArrival: ZBCardOff { override class var arm: String { "chat.openArrival" } }
final class ZBCardOpenEmpty: ZBCardOff { override class var arm: String { "chat.openEmpty" } }
final class ZBCardCellFit: ZBCardOff { override class var arm: String { "chat.cellFit" } }
final class ZBCardNativeKinds: ZBCardOff { override class var arm: String { "chat.nativeKinds" } }

// MARK: The tab bar under a page that opens (TabBarPressHideUITests' two tests that did not terminate)

class ZBPressOff: TabBarPressHideUITests {
    class var arm: String { "off" }

    override func setUp() {
        super.setUp()
        ZeroArm.bisect = ZeroBisect.arguments(type(of: self).arm)
    }

    override func tearDown() {
        ZeroArm.bisect = nil
        super.tearDown()
    }

    @MainActor override func testPageOpenedUnderAPressInEveryLook() {
        let arm = type(of: self).arm
        addTeardownBlock { @MainActor in ZeroBisect.noteAppAfter("everylook", arm: arm) }
        super.testPageOpenedUnderAPressInEveryLook()
    }

    @MainActor override func testPageOpenedWithNoFingerOnTheBarHidesItAtOnce() {
        let arm = type(of: self).arm
        addTeardownBlock { @MainActor in ZeroBisect.noteAppAfter("nofinger", arm: arm) }
        super.testPageOpenedWithNoFingerOnTheBarHidesItAtOnce()
    }

    @MainActor override func testPressSlidOffTheBarHidesItOnThePage() {}
    @MainActor override func testCancelledPressStillHidesTheBar() {}
    @MainActor override func testSystemPromptOverAPressStillHidesTheBar() {}
    @MainActor override func testPressThatEndsOnAnotherTab() {}
    @MainActor override func testPlainTapsAndPressesAreUnchanged() {}
}

final class ZBPressAll: ZBPressOff { override class var arm: String { "all" } }
final class ZBPressShell: ZBPressOff { override class var arm: String { "shell" } }
final class ZBPressChat: ZBPressOff { override class var arm: String { "chat" } }
final class ZBPressStillsOnOpen: ZBPressOff { override class var arm: String { "tabs.stillsOnOpen" } }
final class ZBPressStillsAtRest: ZBPressOff { override class var arm: String { "tabs.stillsAtRest" } }
final class ZBPressPageReads: ZBPressOff { override class var arm: String { "workspaces.pageReads" } }
final class ZBPressScopeRead: ZBPressOff { override class var arm: String { "workspaces.scopeRead" } }
final class ZBPressDiskRead: ZBPressOff { override class var arm: String { "resources.diskRead" } }
final class ZBPressPageInsets: ZBPressOff { override class var arm: String { "tabs.pageInsets" } }
final class ZBPressTabBarApply: ZBPressOff { override class var arm: String { "shell.tabBarApply" } }
