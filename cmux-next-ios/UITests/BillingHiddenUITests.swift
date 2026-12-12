import XCTest

/// Billing is off as v1 ships (`BillingGate`, Aziz 2026-12-03: "hide everything IAP related for
/// now"). With the DEBUG billing rig on (`CMUX_MOBILE_BILLING_DEMO=free`, which hands the app a
/// plans model with Go, Pro and Max offers), every entry point to the plans still shows nothing:
/// setup's plans page (`onboarding`), Settings > Plan (`settings`), the rig's launch sheet and the
/// links a person might try. The Cloud upgrade entry (`cloudUpgrade`) has no control in the app.
/// The DEBUG switch `billing.enabled=on` brings them back, so the same walk proves the gate and
/// not a missing rig. Each state is captured in light and dark
/// (`cmux-next-ios-sim.sh test ui=BillingHiddenUITests`).
final class BillingHiddenUITests: XCTestCase {
    private static let rig = ["CMUX_MOBILE_MOCK_AUTH": "1", "CMUX_MOBILE_BILLING_DEMO": "free"]
    private static let billingOn = ["-devswitch.billing.enabled", "on"]
    private static let billingOff = ["-devswitch.billing.enabled", "off"]
    /// Every identifier a plans surface draws (MobilePlansView, MobileSettingsPlanSection, OnboardingPlansPage).
    private static let planIDs = ["MobileSettingsPlanRow", "BillingPlansView", "BillingCurrentPlan", "BillingRestore",
                                  "BillingManage", "BillingOfferBuy.go", "BillingOfferBuy.pro", "BillingOfferBuy.max",
                                  "setup.plans", "setup.plans.subscribe", "setup.plans.free", "setup.plans.tier"]

    override func setUp() { continueAfterFailure = true }

    @MainActor
    private func launch(_ args: [String], env: [String: String] = rig, look: XCUIDevice.Appearance) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = look
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", look == .dark ? "dark" : "light"] + args
        for (key, value) in env { app.launchEnvironment[key] = value }
        app.launch()
        return app
    }

    @MainActor
    private func shot(_ name: String, _ look: XCUIDevice.Appearance) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "billing-\(name)-\(look == .dark ? "dark" : "light")"
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    private func anyPlanSurface(_ app: XCUIApplication) -> String? {
        Self.planIDs.first { app.descendants(matching: .any)[$0].firstMatch.exists }
            ?? (app.staticTexts["Restore Purchases"].exists ? "Restore Purchases" : nil)
            ?? (app.buttons["Subscribe"].exists ? "Subscribe" : nil)
    }

    /// Settings, reached as a person does: the Settings tab after setup.
    @MainActor
    private func openSettings(_ app: XCUIApplication) {
        app.passFirstRunSetup()
        let devices = app.descendants(matching: .any)["settings.devices"].firstMatch
        if !devices.waitForExistence(timeout: 5) {
            let tab = app.tabBars.buttons["Settings"]
            if tab.waitForExistence(timeout: 20) { tab.tap() }
        }
        XCTAssertTrue(devices.waitForExistence(timeout: 20), "Settings\n\(app.debugDescription)")
        Self.pause(1.5)
    }

    /// `onboarding`: a first run walks every setup page to the Chief tab and never meets the plans page.
    @MainActor
    func testFirstRunHasNoPlansPage() {
        for look in [XCUIDevice.Appearance.light, .dark] {
            let app = launch(["-cmuxMobile.setupComplete", "NO"] + Self.billingOff, look: look)
            var met: [String] = []
            let tabBar = app.tabBars.firstMatch
            let deadline = Date().addingTimeInterval(60)
            while !tabBar.exists, Date() < deadline {
                if let surface = anyPlanSurface(app) { met.append(surface); shot("onboarding-met-plans", look); break }
                if !app.buttons["setup.hello.continue"].exists && !app.buttons["setup.intro.continue"].exists
                    && !app.scrollViews["setup.teams.choose"].exists
                    && !app.buttons["setup.pair-mac.cta"].exists && !app.buttons["Not now"].exists {
                    _ = tabBar.waitForExistence(timeout: 1)
                    continue
                }
                app.tapFirstRunSetupPage()
                Self.pause(0.8)
            }
            XCTAssertEqual(met, [], "\(look): setup showed a plans surface")
            XCTAssertTrue(tabBar.waitForExistence(timeout: 15), "\(look): setup ends on the Chief tab\n\(app.debugDescription)")
            shot("onboarding-ends-home", look)
            app.terminate()
        }
    }

    /// `onboarding`, the capture route: asking for the plans page by name (`-cmux-mobile-setup-step plan`)
    /// draws no plans page while billing is off.
    @MainActor
    func testSetupPlanStepIsSkipped() {
        for look in [XCUIDevice.Appearance.light, .dark] {
            let app = launch(["-cmuxMobile.setupComplete", "NO", "-cmux-mobile-setup-step", "plan"] + Self.billingOff, look: look)
            Self.pause(4)
            XCTAssertNil(anyPlanSurface(app), "\(look): the plans page drew\n\(app.debugDescription)")
            shot("setup-plan-step-off", look)
            app.terminate()
        }
    }

    /// `settings`: Settings has no Plan row, and the rig's launch sheet (`CMUX_MOBILE_BILLING_DEMO_OPEN=1`) does not open.
    @MainActor
    func testSettingsHasNoPlanRow() {
        for look in [XCUIDevice.Appearance.light, .dark] {
            var env = Self.rig
            env["CMUX_MOBILE_BILLING_DEMO_OPEN"] = "1"
            let app = launch(["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "settings"] + Self.billingOff, env: env, look: look)
            Self.pause(3)
            XCTAssertNil(anyPlanSurface(app), "\(look): the rig's plans sheet opened")
            openSettings(app)
            XCTAssertNil(anyPlanSurface(app), "\(look): Settings shows a plans surface\n\(app.debugDescription)")
            shot("settings-off", look)
            // The bottom of Settings too.
            for _ in 0..<6 { app.swipeUp(velocity: .fast) }
            XCTAssertNil(anyPlanSurface(app), "\(look): Settings' bottom shows a plans surface")
            shot("settings-off-bottom", look)
            app.terminate()
        }
    }

    /// Links: none of the paths a person or an agent might write for plans opens anything.
    @MainActor
    func testNoLinkOpensPlans() {
        let app = launch(["-cmuxMobile.setupComplete", "YES"] + Self.billingOff, look: .light)
        app.passFirstRunSetup()
        XCTAssertTrue(app.tabBars.firstMatch.waitForExistence(timeout: 30))
        for link in ["cmux://plans", "cmux://plan", "cmux://billing", "cmux://settings/plan", "cmux://upgrade",
                     "cmux://subscribe", "https://cmux.com/pricing", "cmux-dev://plans"] {
            app.open(URL(string: link)!)
            Self.pause(2)
            if XCUIApplication(bundleIdentifier: "com.apple.mobilesafari").state == .runningForeground {
                XCUIApplication(bundleIdentifier: "com.apple.mobilesafari").terminate()
                app.activate()
            }
            XCTAssertNil(anyPlanSurface(app), "\(link) opened a plans surface")
        }
        app.terminate()
    }

    /// The control: the DEBUG switch on, the same rig shows Settings > Plan and the plans screen.
    @MainActor
    func testTheSwitchBringsBillingBack() {
        for look in [XCUIDevice.Appearance.light, .dark] {
            let app = launch(["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "settings"] + Self.billingOn, look: look)
            openSettings(app)
            let row = app.descendants(matching: .any)["MobileSettingsPlanRow"].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 15), "\(look): billing on must show Settings > Plan\n\(app.debugDescription)")
            shot("settings-on", look)
            row.tap()
            XCTAssertTrue(app.descendants(matching: .any)["BillingPlansView"].firstMatch.waitForExistence(timeout: 15),
                          "\(look): the plans screen")
            Self.pause(2)
            shot("plans-on", look)
            app.terminate()
        }
    }

    private static func pause(_ seconds: Double) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }
}
