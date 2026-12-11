import XCTest

/// Typing "/" at the largest accessibility text size froze the app on an iPhone 16e (I35 agent chat
/// audit, finding 1). The composer card and one command row there are taller than the room above
/// the keyboard; the slash list's cap was its own window y less a ceiling, the overflowing stack
/// moved with its own height, and SwiftUI re-laid it out forever inside the keyboard's layout pass
/// (the main thread at 100%, the screen frozen for minutes).
///
/// Run it on the small phone, where the old code hangs: `cmux-next-ios-sim.sh test
/// ui=AgentChatSlashLargeTextUITests device=iPhone,16e video`. On a taller phone the stack fits and
/// the old code passes too. It drives the DEBUG agent chat gallery's `composer-focused` state (the
/// shipping composer, a mock agent, an empty draft): it taps the "Reply…" capsule, types "/" as a
/// person would, and picks a command from the list, in light and in dark.
final class AgentChatSlashLargeTextUITests: XCTestCase {
    /// The app's main-thread stall stacks (MainStallWatchdog: a main thread that has not run a
    /// turn for 2 s), on the host. The hang meter: the test fails on any stall.
    private let stallLog = "/tmp/cmux-stall-\(UUID().uuidString).txt"

    override func setUp() {
        continueAfterFailure = false
    }

    override func tearDown() {
        if let text = try? String(contentsOfFile: stallLog, encoding: .utf8) {
            let attachment = XCTAttachment(string: text)
            attachment.name = "main-stall-stacks"
            attachment.lifetime = .keepAlways
            add(attachment)
            print("CMUX_MAIN_STALL \(Self.stalls(in: text)) stalls")
            try? FileManager.default.removeItem(atPath: stallLog)
        }
    }

    @MainActor
    func testSlashListAtLargestTextSizeKeepsTheAppResponsiveLight() {
        typeSlashAndPick(appearance: "light")
    }

    @MainActor
    func testSlashListAtLargestTextSizeKeepsTheAppResponsiveDark() {
        typeSlashAndPick(appearance: "dark")
    }

    @MainActor
    private func typeSlashAndPick(appearance: String) {
        let app = XCUIApplication()
        app.launchArguments = [
            "-cmux-mobile-agent-chat-gallery", "composer-focused",
            "-cmux-mobile-gallery-appearance", appearance,
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ]
        app.launchEnvironment["CMUX_MOBILE_STALL_WATCHDOG"] = "1"
        app.launchEnvironment["CMUX_MOBILE_STALL_LOG"] = stallLog
        app.launchArguments += ZeroArm.arguments
        app.launch()
        XCTAssertTrue(app.descendants(matching: .any)["chatGallery.ready.composer-focused"].waitForExistence(timeout: 30),
                      "the gallery's focused composer never became ready")
        // The composer may come up as the "Reply…" capsule (an empty draft does not expand it) or
        // already expanded without the keyboard (seen on the iPhone 17 Pro): tap whichever shows,
        // as a person does, to put the field in focus.
        let field = app.textViews.firstMatch
        if !app.keyboards.firstMatch.waitForExistence(timeout: 3) {
            if field.exists {
                field.tap()
            } else {
                let capsule = app.descendants(matching: .any)["agentChat.composer.collapsed"].firstMatch
                XCTAssertTrue(capsule.waitForExistence(timeout: 10), "no composer capsule or field to tap")
                capsule.tap()
            }
        }
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "the composer never took the keyboard")
        dismissKeyboardIntro(app)
        XCTAssertTrue(field.waitForExistence(timeout: 10), "no composer field")
        shot(app, "slash-ax5-\(appearance)__0-focused")

        // The key that hung: "/" opens the command list over the composer.
        let typedAt = Date()
        app.typeText("/")
        wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "/"), object: field)], timeout: 15)
        let anyRow = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "/")).firstMatch
        XCTAssertTrue(anyRow.waitForExistence(timeout: 10), "\"/\" opened no command list")
        let opened = Date().timeIntervalSince(typedAt)
        report("slash-open-seconds", String(format: "%.2f", opened))
        // A hang is minutes; XCUITest's own key and query round trips take a second or two on a busy host.
        XCTAssertLessThan(opened, 10, "the command list took \(opened) s to open after \"/\"")
        // The list over the keyboard, held for the recording.
        Thread.sleep(forTimeInterval: 2)
        shot(app, "slash-ax5-\(appearance)__1-open")

        // A hung main thread answers no query and takes no key: the field takes the next one, and
        // the list narrows to the commands that start with "s".
        app.typeText("s")
        wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "/s"), object: field)], timeout: 15)
        let status = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "/status")).firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 10), "no /status row for /s")
        Thread.sleep(forTimeInterval: 1.5)
        shot(app, "slash-ax5-\(appearance)__2-typed")

        // Picking a command puts it in the field, ready for its arguments, and closes the list.
        XCTAssertTrue(status.isHittable, "the /status row is not hittable (clipped or under the keyboard)")
        status.tap()
        wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "/status "), object: field)], timeout: 15)
        let closed = NSPredicate(format: "exists == false")
        wait(for: [XCTNSPredicateExpectation(predicate: closed, object: status)], timeout: 10)
        Thread.sleep(forTimeInterval: 1)
        shot(app, "slash-ax5-\(appearance)__3-picked")

        // The hang meter: the main thread never went 2 s without a turn.
        let stallText = (try? String(contentsOfFile: stallLog, encoding: .utf8)) ?? ""
        XCTAssertTrue(stallText.contains("watchdog started"), "the stall watchdog never started")
        let stalls = Self.stalls(in: stallText)
        report("main-thread-stalls", "\(stalls)")
        XCTAssertEqual(stalls, 0, "the main thread stalled \(stalls) times (stacks attached)")
    }

    private static func stalls(in text: String) -> Int {
        text.components(separatedBy: "main thread busy").count - 1
    }

    @MainActor
    private func report(_ name: String, _ value: String) {
        print("CMUX_SLASH_AX5 \(name)=\(value)")
        let attachment = XCTAttachment(string: value)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// A new simulator's first keyboard shows the system's slide-to-type introduction over the
    /// app; it is not the app's, so it is dismissed first.
    @MainActor
    private func dismissKeyboardIntro(_ app: XCUIApplication) {
        for owner in [app, XCUIApplication(bundleIdentifier: "com.apple.springboard")] {
            let button = owner.buttons["Continue"].firstMatch
            if button.waitForExistence(timeout: 1.5), button.isHittable {
                button.tap()
                Thread.sleep(forTimeInterval: 0.8)
                return
            }
        }
    }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
