import XCTest

/// The bottom tab bar stays fully visible while content scrolls: scrolling down never
/// minimizes it to the selected tab's pill. Real swipes on the tabs' root lists and on a
/// long pushed Settings page, against mock data. Chief's root is its conversation (2026-12-06),
/// whose transcript scrolls with a long history under the same bar.
final class TabBarVisibilityUITests: XCTestCase {
    private static let tabs = ["Chief", "Workspaces", "Feed", "Settings"]

    override func setUp() {
        continueAfterFailure = true
    }

    /// The largest text size, so the mock workspaces overflow the screen and the list scrolls.
    @MainActor func testWorkspacesKeepsTabBarWhileScrolling() {
        checkScrolling(tab: "workspaces",
                       extraArguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"],
                       scrolls: "workspace.row.ws-cmux")
    }
    @MainActor func testFeedKeepsTabBarWhileScrolling() { checkScrolling(tab: "feed") }
    /// The Chief tab's root conversation, with a long history to scroll through.
    @MainActor func testChiefKeepsTabBarWhileScrolling() {
        checkScrolling(tab: "chief", extraArguments: ["-cmux-mobile-chief-long-history"])
    }
    @MainActor func testSettingsKeepsTabBarWhileScrolling() { checkScrolling(tab: "settings") }

    @MainActor func testSettingsPageKeepsTabBarWhileScrolling() {
        checkScrolling(tab: "settings", extraArguments: ["-cmux-mobile-settings-page", "acknowledgements"])
    }

    /// Launches on `tab`, swipes the content up (scrolls down) and back, and checks that
    /// every tab button keeps its frame and stays hittable after each swipe. `scrolls` names
    /// a row that must move on the first swipe, proving the content really scrolled.
    @MainActor
    private func checkScrolling(tab: String, extraArguments: [String] = [], scrolls rowID: String? = nil) {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        // The Feed tab shows only with its developer switch on (FeedHiddenUITests): this suite checks all four.
        app.launchArguments += ["-cmux-mobile-tab", tab, "-cmux-mobile-no-restore", "-devswitch.features.feed", "on"] + extraArguments
        app.launchArguments += ZeroArm.arguments
        app.launch()
        // First run of mock data: pick the team.
        app.passFirstRunSetup()

        let buttons = Self.tabs.map { app.tabBars.buttons[$0] }
        XCTAssertTrue(buttons[0].waitForExistence(timeout: 30), "tab bar\n\(app.debugDescription)")
        let name = extraArguments.first == "-cmux-mobile-settings-page" ? "\(tab)-\(extraArguments[1])" : tab
        let row = rowID.map { app.buttons[$0] }
        if let row { XCTAssertTrue(row.waitForExistence(timeout: 15), "\(name): row \(rowID ?? "")") }
        let rowTop = row?.frame.minY
        let before = buttons.map(\.frame)
        attach(app, "\(name)-before")

        for (step, direction) in ["up", "up", "up", "down", "up"].enumerated() {
            if direction == "up" { app.swipeUp(velocity: .fast) } else { app.swipeDown(velocity: .fast) }
            if step == 0, let row, let rowTop {
                XCTAssertTrue(!row.exists || row.frame.minY < rowTop - 50, "\(name): the content did not scroll")
            }
            let after = buttons.map(\.frame)
            for (index, button) in buttons.enumerated() {
                XCTAssertTrue(button.isHittable, "\(name): \(Self.tabs[index]) not hittable after swipe \(step + 1) (\(direction))")
                XCTAssertEqual(after[index], before[index],
                               "\(name): \(Self.tabs[index]) moved or shrank after swipe \(step + 1) (\(direction))")
            }
            print("CMUX_MOBILE_TABBAR \(name) swipe \(step + 1) \(direction): \(after.map { "\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))" })")
            if step == 2 { attach(app, "\(name)-scrolled") }
        }
        attach(app, "\(name)-after")
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
