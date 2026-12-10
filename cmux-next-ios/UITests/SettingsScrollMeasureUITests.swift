import XCTest

/// Measures Settings scrolling in the conditions it was seen to hitch or shift in (no assertions; the
/// regression checks are SettingsScrollUITests): the root idle, under a busy Mac (84 workspaces, 12
/// changes a second), at AX3 and AX5, opened from Workspaces under a busy Mac; and the longer pages
/// under a busy Mac and at AX5. Each step prints the Settings scroll probe's reading
/// (`SSPROBE <case> <step> :: frames=… hitches=… hitchMs=… shifts=… bodies=…`) and takes a frame.
final class SettingsScrollMeasureUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    static let stress = ["CMUX_MOBILE_STRESS_MOCK": "84", "CMUX_MOBILE_STRESS_MOCK_RATE": "12"]
    static let ax = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
    static let ax5 = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
    static let large = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryExtraExtraExtraLarge"]

    @MainActor func testA_RootIdle() { root("idle", env: [:], args: []) }
    @MainActor func testB_RootStress() { root("stress", env: Self.stress, args: []) }
    @MainActor func testC_RootAX() { root("ax", env: [:], args: Self.ax) }
    @MainActor func testD_RootAX5() { root("ax5", env: [:], args: Self.ax5) }
    @MainActor func testF_RootFirstOpenFromWorkspaces() { root("firstOpen", env: Self.stress, args: [], startTab: "workspaces") }
    @MainActor func testH_Pages() {
        for page in ["devices", "browser", "transport", "acknowledgements", "devSwitches", "folderAccess"] {
            let app = launch(env: Self.stress, args: ["-cmux-mobile-settings-page", page])
            pause(2)
            scroll(app, "page-\(page)", passes: 1)
            app.terminate()
        }
    }
    @MainActor func testI_PagesAX5() {
        for page in ["devices", "terminal", "browser", "transport", "folderAccess", "notifications"] {
            let app = launch(env: [:], args: ["-cmux-mobile-settings-page", page] + Self.ax5)
            pause(2)
            scroll(app, "pageAX5-\(page)", passes: 1)
            app.terminate()
        }
    }

    @MainActor private func root(_ name: String, env: [String: String], args: [String], appearance: String = "dark", startTab: String = "settings") {
        let app = launch(env: env, args: args, appearance: appearance, tab: startTab)
        if startTab != "settings" {
            pause(3)
            app.tabBars.buttons["Settings"].tap()
        }
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 20), name)
        report(app, "\(name) open")
        pause(0.4); report(app, "\(name) t0.4")
        pause(1.6); report(app, "\(name) t2")
        shot(app, "\(name)-top")
        scroll(app, name, passes: 1)
        app.terminate()
    }

    @MainActor private func scroll(_ app: XCUIApplication, _ name: String, passes: Int) {
        let list = app.collectionViews.firstMatch
        guard list.waitForExistence(timeout: 20) else { XCTFail("\(name): no list"); return }
        report(app, "\(name) start")
        for pass in 0..<passes {
            for _ in 0..<4 { list.swipeUp(velocity: .fast); pause(0.25) }
            pause(1.2); report(app, "\(name) p\(pass) flickDown")
            for _ in 0..<4 { list.swipeDown(velocity: .fast); pause(0.25) }
            pause(1.2); report(app, "\(name) p\(pass) flickUp")
            for _ in 0..<6 { drag(list, up: true) }
            pause(1.0); report(app, "\(name) p\(pass) dragDown")
            shot(app, "\(name)-p\(pass)-bottom")
            for _ in 0..<6 { drag(list, up: false) }
            pause(1.0); report(app, "\(name) p\(pass) dragUp")
        }
    }

    @MainActor private func drag(_ list: XCUIElement, up: Bool) {
        let from = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: up ? 0.72 : 0.32))
        let to = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: up ? 0.32 : 0.72))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: 300, thenHoldForDuration: 0.05)
    }

    @MainActor private func report(_ app: XCUIApplication, _ tag: String) {
        let probe = app.otherElements["settings.scroll.probe"].firstMatch
        let any = probe.exists ? probe : app.descendants(matching: .any)["settings.scroll.probe"].firstMatch
        print("SSPROBE \(tag) :: \((any.value as? String) ?? "none")")
    }

    @MainActor private func launch(env: [String: String], args: [String], appearance: String = "dark", tab: String = "settings") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        for (k, v) in env { app.launchEnvironment[k] = v }
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", tab,
                                "-cmuxMobile.settings.appearance", appearance, "-cmux-mobile-settings-scroll-probe"] + args
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    @MainActor private func shot(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }

    private func pause(_ s: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(s)) }
}
