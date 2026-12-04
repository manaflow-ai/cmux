import XCTest

/// Copy said twice, or explanation the Mac doesn't show, in light and dark (DEBUG mock data):
/// - the Chief transcript's start line ("Chief" / "Runs your agents") under a header that says Chief;
/// - Chief's info page footers ("These settings apply to this iPhone.", "Chief's memory and traces
///   open on the Mac."), with Hide Alerts and Send Read Receipts kept;
/// - Settings → Terminal's footer under Terminal Size When Shared, the sizing page's long footer,
///   and a Mac's sizing page's section header, which repeated the page it opens from.
final class QuietCopyCaptureUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase

    private static let removed = [
        "Runs your agents",
        "These settings apply to this iPhone.",
        "Chief's memory and traces open on the Mac.",
        "Choose which device controls the shared terminal's size.",
        "How a terminal is sized when this iPhone and other devices show it at once. Each Mac keeps its own setting.",
    ]

    /// Drags the transcript down until its first row is on screen.
    @MainActor
    static func scrollToTop(_ app: XCUIApplication, times: Int = 5) -> String? {
        for _ in 0..<times {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)))
        }
        return nil
    }

    @MainActor
    static func openFirstMac(_ app: XCUIApplication) -> String? {
        C.tap(app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Mac'")).firstMatch, "a Mac row")
    }

    @MainActor
    func testQuietCopyStates() {
        let g = "Quiet copy"
        capture([
            Scene(group: g, id: "chief-conversation-top", args: ["-cmux-mobile-demo", "chief-open"], settle: 5) { app in
                Self.scrollToTop(app)
            },
            Scene(group: g, id: "chief-info", args: ["-cmux-mobile-demo", "chief-settings"], settle: 7),
            Scene(group: g, id: "chief-info-bottom", args: ["-cmux-mobile-demo", "chief-settings"], settle: 7) { app in
                C.scrollDown(app, times: 3)
            },
            Scene(group: g, id: "settings-terminal", args: ["-cmux-mobile-settings-page", "terminal"], settle: 3.5),
            Scene(group: g, id: "settings-terminal-sizing", args: ["-cmux-mobile-settings-page", "terminalSizing"], settle: 3.5),
            Scene(group: g, id: "settings-terminal-sizing-mac", args: ["-cmux-mobile-settings-page", "terminalSizing"], settle: 3.5) { app in
                C.steps([{ Self.openFirstMac(app) }, { C.wait(C.any(app, "sizing.mode"), "size picker", timeout: 10) }])
            },
        ])
    }

    /// The same, asserted: the removed copy is gone and the controls beside it stay.
    @MainActor
    func testQuietCopyRemoved() {
        func launch(_ args: [String]) -> XCUIApplication {
            let app = XCUIApplication()
            app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
            app.launchArguments += ["-cmuxMobile.setupComplete", "YES"] + args
            app.launch()
            return app
        }
        func shows(_ app: XCUIApplication, _ text: String) -> Bool {
            app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch.exists
        }
        func noneRemoved(_ app: XCUIApplication, _ screen: String) {
            for text in Self.removed { XCTAssertFalse(shows(app, text), "\(screen) still says \"\(text)\"") }
        }

        var app = launch(["-cmux-mobile-demo", "chief-open"])
        C.pause(5)
        _ = Self.scrollToTop(app)
        C.pause(1)
        XCTAssertTrue(C.any(app, "conversation.header.name").exists, "the header names Chief")
        noneRemoved(app, "Chief's transcript")
        app.terminate()

        app = launch(["-cmux-mobile-demo", "chief-settings"])
        C.pause(7)
        XCTAssertTrue(C.any(app, "chief.settings.hideAlerts").exists, "Hide Alerts stays")
        XCTAssertTrue(C.any(app, "chief.settings.readReceipts").exists, "Send Read Receipts stays")
        _ = C.scrollDown(app, times: 3)
        C.pause(1)
        noneRemoved(app, "Chief's info page")
        app.terminate()

        app = launch(["-cmux-mobile-settings-page", "terminal"])
        C.pause(3.5)
        XCTAssertTrue(C.any(app, "settings.terminalSizing").exists, "the Terminal Size When Shared link stays")
        noneRemoved(app, "Settings → Terminal")
        app.terminate()

        app = launch(["-cmux-mobile-settings-page", "terminalSizing"])
        C.pause(3.5)
        XCTAssertTrue(shows(app, "Each Mac keeps its own setting."), "the sizing page keeps one short footer")
        noneRemoved(app, "Terminal Size When Shared")
        XCTAssertNil(Self.openFirstMac(app))
        XCTAssertTrue(C.any(app, "sizing.mode").waitForExistence(timeout: 10), "a Mac's page shows its size picker")
        let header = app.collectionViews.staticTexts.matching(NSPredicate(format: "label == %@", "Terminal Size When Shared")).firstMatch
        XCTAssertFalse(header.exists, "a Mac's page doesn't repeat the page it opens from")
        app.terminate()
    }
}
