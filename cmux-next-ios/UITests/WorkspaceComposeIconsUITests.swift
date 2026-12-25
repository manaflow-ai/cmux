import XCTest

/// The New Workspace panel under every New Workspace Icons treatment (Developer > Switches,
/// `devswitch.compose.icons`), in light and dark, at small, default, large and Accessibility text sizes.
/// Each treatment keeps the row's height at every size, so switching it never moves the panel's rows
/// or the New Workspace pill. The screenshots (`compose-icons-<style>-<look>-<size>`) are the review set.
final class WorkspaceComposeIconsUITests: XCTestCase {
    private static let styles = ["tile", "bare", "soft", "circle", "baseline", "filled"]
    private static let sizes = [
        ("S", "UICTContentSizeCategoryS"), ("L", "UICTContentSizeCategoryL"),
        ("XXXL", "UICTContentSizeCategoryXXXL"), ("AX3", "UICTContentSizeCategoryAccessibilityXXXL"),
    ]

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor func testComposeIconsDark() { capture(look: "dark") }
    @MainActor func testComposeIconsLight() { capture(look: "light") }

    @MainActor
    private func capture(look: String) {
        XCUIDevice.shared.orientation = .portrait
        for (size, category) in Self.sizes {
            var heights: [String: CGFloat] = [:]
            for style in Self.styles {
                heights[style] = open(style: style, look: look, size: size, category: category)
            }
            let base = heights["tile"] ?? 0
            for (style, height) in heights {
                XCTAssertEqual(height, base, accuracy: 2, "\(style) keeps the row height of today's tile at \(size) (\(look))")
            }
        }
    }

    /// Opens the panel under one treatment, saves its screenshot, and returns Browse Folders' row height.
    @MainActor
    private func open(style: String, look: String, size: String, category: String) -> CGFloat {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += [
            "-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore", "-cmux-mobile-reset-folder-access",
            "-devswitch.compose.icons", style, "-cmuxMobile.settings.appearance", look,
            "-UIPreferredContentSizeCategoryName", category,
        ]
        app.launch()
        app.passFirstRunSetup()
        let new = app.buttons.matching(identifier: "workspaces.new").firstMatch
        XCTAssertTrue(new.waitForExistence(timeout: 30), "New Workspace compose button (\(style) \(look) \(size))")
        new.tap()
        let primary = app.buttons.matching(identifier: "workspaces.new.primary").firstMatch
        let browse = app.buttons.matching(identifier: "workspaces.browseFolders").firstMatch
        XCTAssertTrue(primary.waitForExistence(timeout: 5), "the panel opened (\(style) \(look) \(size))")
        XCTAssertTrue(browse.waitForExistence(timeout: 5), "Browse Folders row (\(style) \(look) \(size))")
        // The open animation ends within half a second: wait until the pill holds still.
        var last = primary.frame
        var still = 0
        let deadline = Date().addingTimeInterval(5)
        while still < 3 && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
            let now = primary.frame
            still = now == last ? still + 1 : 0
            last = now
        }
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "compose-icons-\(style)-\(look)-\(size)"
        shot.lifetime = .keepAlways
        add(shot)
        let height = browse.frame.height
        app.terminate()
        return height
    }
}
