import XCTest

/// In-action states report, lane `onboarding` (cmuxterm-hq `reports/ios-states/lane-onboarding.json`): sign-in,
/// setup, the onboarding plans page, Settings' pages, the app lock and the notifications, each reached with real
/// taps from launch while a mock-layer fault (`CMUX_MOBILE_FAULTS`, `MockFaults` in each module) makes the real
/// code path slow, fail or come back empty underneath the real screen.
final class InActionOnboardingCaptureUITests: InActionCaptureCase {
    /// Signed out at the real Welcome, on mock auth.
    static let signedOut = ["CMUX_MOBILE_MOCK_AUTH": "1", "CMUX_MOBILE_CLEAR_AUTH": "1"]
    /// Billing is off in v1 (BillingGate): its real developer switch turns it on, over the DEBUG in-memory App Store.
    static let billingArgs = ["-devswitch.billing.enabled", "on"]

    /// Every scene but the lock's pins Require Face ID off for its launch (the argument domain, never stored): a
    /// lock left on by an earlier run on the same simulator would cover every screen.
    @MainActor
    override func run(_ scenes: [Scene]) {
        super.run(scenes.map { scene in
            var scene = scene
            if !scene.args.contains("-cmuxMobile.settings.requireFaceID") {
                scene.args += ["-cmuxMobile.settings.requireFaceID", "NO"]
            }
            return scene
        })
    }

    // MARK: Reach helpers

    /// Scrolls the screen until `element` is on screen and hittable.
    @MainActor
    static func reveal(_ app: XCUIApplication, _ element: XCUIElement, _ what: String, swipes: Int = 8) -> String? {
        for _ in 0...swipes {
            if element.exists, C.onScreen(element), element.isHittable { return nil }
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.38)))
            pause(0.4)
        }
        return element.exists && element.isHittable ? nil : "no \(what) on screen"
    }

    /// Scrolls to `element` and taps it.
    @MainActor
    static func scrollTap(_ app: XCUIApplication, _ element: XCUIElement, _ what: String) -> String? {
        _ = element.waitForExistence(timeout: 6)
        if let miss = reveal(app, element, what) { return miss }
        return C.tap(element, what)
    }

    @MainActor
    static func labeled(_ app: XCUIApplication, _ text: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", text)).firstMatch
    }

    /// The Settings tab, then a row by its label or identifier.
    @MainActor
    static func settingsRow(_ app: XCUIApplication, id: String? = nil, label: String? = nil) -> String? {
        C.steps([
            { C.tabBar(app, "Settings") },
            {
                let row = id.map { C.any(app, $0) } ?? labeled(app, label ?? "")
                return scrollTap(app, row, "Settings row \(id ?? label ?? "")")
            },
        ])
    }

    /// Welcome → Continue with email → the address, sent with Return.
    @MainActor
    static func emailSent(_ app: XCUIApplication, address: String = "someone@example.com") -> String? {
        C.steps([
            { C.tap(labeled(app, "Continue with email"), "Continue with email", timeout: 25) },
            {
                // The address field takes focus as the sheet opens (its keyboard is up); tap it only if not.
                if app.keyboards.firstMatch.waitForExistence(timeout: 8) { return nil }
                return C.showKeyboard(app, field: app.textFields.firstMatch, "email field")
            },
            { app.typeText(address + "\n"); return nil },
        ])
    }

    /// Setup's intro: Skip.
    @MainActor
    static func skipIntro(_ app: XCUIApplication) -> String? {
        C.tap(app.buttons["setup.intro.skip"], "intro Skip", timeout: 25)
    }

    /// Settings → Account.
    @MainActor
    static func account(_ app: XCUIApplication) -> String? { settingsRow(app, label: "Aziz Albahar") }

    /// Settings → Plan (billing switch on).
    @MainActor
    static func plans(_ app: XCUIApplication) -> String? { settingsRow(app, id: "MobileSettingsPlanRow") }

    /// Settings → Terminal → Terminal Size When Shared.
    @MainActor
    static func sizing(_ app: XCUIApplication) -> String? {
        C.steps([
            { settingsRow(app, label: "Terminal") },
            { C.tap(C.any(app, "settings.terminalSizing"), "Terminal Size When Shared row") },
        ])
    }

    /// Pulls a list down and holds it while its refresh runs.
    @MainActor
    static func pull(_ app: XCUIApplication) -> String? {
        let ledger = app.descendants(matching: .any)["refresh.ledger"]
        func began() -> Bool {
            guard ledger.exists, let value = ledger.value as? String else { return false }
            return !value.contains("began=0 ")
        }
        for _ in 0..<3 {
            pause(0.6)
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
            from.press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.995)),
                       withVelocity: .slow, thenHoldForDuration: 0.25)
            if began() || app.activityIndicators.firstMatch.waitForExistence(timeout: 1) { return nil }
        }
        return "no refresh spinner after the pull"
    }

    /// The refresh ledger's readout (DEBUG), so a pull is known to have started a refresh.
    static let ledger = ["CMUX_MOBILE_REFRESH_LEDGER": "1"]

    /// Scrolls a lazy list down so its lower sections (a result message under the offers) are built.
    @MainActor
    static func scrollDown(_ app: XCUIApplication, times: Int = 2) -> String? {
        pause(0.8)
        for _ in 0..<times {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)))
            pause(0.4)
        }
        return nil
    }

    // MARK: Welcome and email sign-in

    @MainActor
    func testWelcomeAndEmail() {
        run([
            Scene(id: "welcome-provider-busy", env: Self.signedOut, faults: "auth.signin=hang", signedIn: false,
                  reach: { app in C.tap(Self.labeled(app, "Continue with Google"), "Continue with Google", timeout: 25) },
                  hold: 1.2),
            Scene(id: "welcome-sign-in-error", env: Self.signedOut, faults: "auth.signin=offline", signedIn: false,
                  reach: { app in C.tap(Self.labeled(app, "Continue with Google"), "Continue with Google", timeout: 25) },
                  expect: "You're offline"),
            Scene(id: "welcome-sign-in-error+unreachable", env: Self.signedOut, faults: "auth.signin=unreachable", signedIn: false,
                  reach: { app in C.tap(Self.labeled(app, "Continue with GitHub"), "Continue with GitHub", timeout: 25) },
                  expect: "Couldn't reach the sign-in service"),
            Scene(id: "welcome-sign-in-error+provider", env: Self.signedOut, faults: "auth.signin=fail", signedIn: false,
                  reach: { app in C.tap(Self.labeled(app, "Continue with Google"), "Continue with Google", timeout: 25) },
                  expect: "Couldn't sign in with Google"),
            Scene(id: "email-sending", env: Self.signedOut.merging(["CMUX_MOBILE_MOCK_AUTH_DELAY": "120"]) { $1 }, signedIn: false,
                  reach: { app in Self.emailSent(app) }, hold: 1.2),
            Scene(id: "email-send-error", env: Self.signedOut, faults: "auth.send=offline", signedIn: false,
                  reach: { app in Self.emailSent(app) }, expect: "No internet connection"),
            Scene(id: "email-code-verifying", env: Self.signedOut, faults: "auth.verify=hang", signedIn: false,
                  reach: { app in
                      C.steps([
                          { Self.emailSent(app) },
                          { C.wait(app.textFields["Code"].firstMatch, "code field") },
                          { app.textFields["Code"].firstMatch.typeText("424242"); return nil },
                      ])
                  }, hold: 1.2),
            Scene(id: "email-code-wrong", env: Self.signedOut, signedIn: false,
                  reach: { app in
                      C.steps([
                          { Self.emailSent(app) },
                          { C.wait(app.textFields["Code"].firstMatch, "code field") },
                          { app.textFields["Code"].firstMatch.typeText("111111"); return nil },
                      ])
                  }, expect: "Invalid code", hold: 0.8),
        ])
    }

    // MARK: Setup

    @MainActor
    func testSetup() {
        run([
            Scene(id: "setup-teams-loading", env: ["CMUX_MOBILE_MOCK_TEAMS_DELAY": "120"], setupDone: false,
                  reach: { app in Self.skipIntro(app) }, expectID: "setup.teams.loading", hold: 0.8),
            Scene(id: "setup-teams-failed", env: ["CMUX_MOBILE_MOCK_TEAMS_DELAY": "3"], faults: "auth.teams=fail", setupDone: false,
                  reach: { app in Self.skipIntro(app) }, expect: "Couldn't load your teams", hold: 0.6,
                  after: { [unowned self] app in
                      // Retry: the row's spinner while the list loads again (3 s), then the failure again.
                      if C.tap(app.buttons["Retry"].firstMatch, "Retry") == nil {
                          Self.pause(0.8)
                          extraShot("setup-teams-failed", "retrying")
                      }
                  }),
            Scene(id: "setup-create-team-error", faults: "auth.createteam=fail:2", setupDone: false,
                  reach: { [unowned self] app in
                      C.steps([
                          { Self.skipIntro(app) },
                          { C.tap(C.any(app, "setup.teams.create"), "Create a team row") },
                          { C.showKeyboard(app, field: app.textFields["Team name"].firstMatch, "team name field") },
                          { app.typeText("Rockets"); return nil },
                          { C.tap(app.buttons["Create team"].firstMatch, "Create team") },
                          { Self.pause(0.8); self.extraShot("setup-create-team-error", "creating"); return nil },
                      ])
                  }, expect: "went wrong"),
            Scene(id: "setup-connect-mac-waiting", faults: "macs.account=empty", setupDone: false,
                  reach: { app in
                      C.steps([
                          { Self.skipIntro(app) },
                          { C.tap(Self.labeled(app, "Manaflow"), "Manaflow team") },
                      ])
                  }, expect: "Waiting for your Mac", hold: 1),
            Scene(id: "setup-mac-approval-states", args: ["-cmux-mobile-setup-approval", "refused,unreachable"], setupDone: false,
                  reach: { app in
                      C.steps([{ Self.skipIntro(app) }, { C.tap(Self.labeled(app, "Manaflow"), "Manaflow team") }])
                  }, expect: "didn't allow"),
            Scene(id: "setup-mac-approval-states+signed-out", args: ["-cmux-mobile-setup-approval", "signed-out,failed-retry"], setupDone: false,
                  reach: { app in
                      C.steps([{ Self.skipIntro(app) }, { C.tap(Self.labeled(app, "Manaflow"), "Manaflow team") }])
                  }, expect: "Sign in again"),
            Scene(id: "setup-mac-approval-states+connecting", args: ["-cmux-mobile-setup-approval", "connecting,failed"], setupDone: false,
                  reach: { app in
                      C.steps([{ Self.skipIntro(app) }, { C.tap(Self.labeled(app, "Manaflow"), "Manaflow team") }])
                  }, expect: "Connecting to", hold: 0.8),
            Scene(id: "setup-mac-approval-states+asking", args: ["-cmux-mobile-setup-approval", "asking"], setupDone: false,
                  reach: { app in
                      C.steps([{ Self.skipIntro(app) }, { C.tap(Self.labeled(app, "Manaflow"), "Manaflow team") }])
                  }, expect: "Allow this iPhone", hold: 0.8),
        ])
    }

    // MARK: Onboarding plans (billing on)

    /// Setup to its last page, the plans: Skip, Manaflow, Not now on notifications when asked.
    @MainActor
    static func toPlans(_ app: XCUIApplication) -> String? {
        C.steps([
            { Self.skipIntro(app) },
            { C.tap(Self.labeled(app, "Manaflow"), "Manaflow team") },
            {
                let notNow = C.any(app, "setup.notifications.not-now")
                if notNow.waitForExistence(timeout: 4) { _ = C.tap(notNow, "notifications Not now") }
                return C.wait(C.any(app, "setup.plans"), "setup plans page", timeout: 15)
            },
        ])
    }

    @MainActor
    func testOnboardingPlans() {
        let free = ["CMUX_MOBILE_BILLING_DEMO": "free"]
        run([
            Scene(id: "plans-loading", args: Self.billingArgs, env: free, faults: "billing.account=hang", setupDone: false,
                  reach: { app in Self.toPlans(app) }, expectID: "setup.plans.loading", hold: 0.8),
            Scene(id: "plans-unavailable", args: Self.billingArgs, env: free, faults: "billing.products=fail", setupDone: false,
                  reach: { app in Self.toPlans(app) }, expectID: "setup.plans.failed"),
            Scene(id: "plans-purchase-states", args: Self.billingArgs, env: free, faults: "billing.purchase=hang", setupDone: false,
                  reach: { app in C.steps([{ Self.toPlans(app) }, { C.tap(C.any(app, "setup.plans.subscribe"), "Subscribe") }]) },
                  expect: "Completing your purchase", hold: 0.8),
            Scene(id: "plans-purchase-states+pending", args: Self.billingArgs, env: free, faults: "billing.purchase=pending", setupDone: false,
                  reach: { app in C.steps([{ Self.toPlans(app) }, { C.tap(C.any(app, "setup.plans.subscribe"), "Subscribe") }]) },
                  expect: "waiting for approval"),
            Scene(id: "plans-purchase-states+awaiting-server", args: Self.billingArgs, env: free, faults: "billing.purchase=deferred",
                  setupDone: false,
                  reach: { app in C.steps([{ Self.toPlans(app) }, { C.tap(C.any(app, "setup.plans.subscribe"), "Subscribe") }]) },
                  expect: "as soon as cmux confirms"),
            Scene(id: "plans-purchase-states+not-allowed", args: Self.billingArgs, env: free, faults: "billing.purchase=notallowed",
                  setupDone: false,
                  reach: { app in C.steps([{ Self.toPlans(app) }, { C.tap(C.any(app, "setup.plans.subscribe"), "Subscribe") }]) },
                  expect: "aren't allowed"),
            Scene(id: "plans-purchase-states+failed", args: Self.billingArgs, env: free, faults: "billing.purchase=store", setupDone: false,
                  reach: { app in C.steps([{ Self.toPlans(app) }, { C.tap(C.any(app, "setup.plans.subscribe"), "Subscribe") }]) },
                  expect: "didn't go through"),
        ])
    }

    // MARK: Settings: Account, Team, app lock

    @MainActor
    func testSettingsAccountTeam() {
        run([
            Scene(id: "settings-signin-methods-loading", faults: "auth.methods=hang",
                  reach: { app in Self.account(app) }, expect: "Loading", hold: 0.8),
            Scene(id: "settings-signin-methods-failed", faults: "auth.methods=fail",
                  reach: { app in Self.account(app) }, expect: "Couldn't load your sign-in methods"),
            Scene(id: "settings-signin-methods-empty", faults: "auth.methods=empty",
                  reach: { app in Self.account(app) }, expect: "No sign-in methods"),
            Scene(id: "settings-delete-account", faults: "auth.delete=fail:3",
                  reach: { [unowned self] app in
                      C.steps([
                          { Self.account(app) },
                          { Self.scrollTap(app, C.any(app, "settings.deleteAccount"), "Delete Account") },
                          { C.tap(app.alerts.buttons["Delete Account"].firstMatch, "alert Delete Account") },
                          { Self.pause(1); self.extraShot("settings-delete-account", "deleting"); return nil },
                      ])
                  }, expect: "Account not deleted"),
            Scene(id: "settings-delete-account+offline", faults: "auth.delete=offline",
                  reach: { app in
                      C.steps([
                          { Self.account(app) },
                          { Self.scrollTap(app, C.any(app, "settings.deleteAccount"), "Delete Account") },
                          { C.tap(app.alerts.buttons["Delete Account"].firstMatch, "alert Delete Account") },
                      ])
                  }, expect: "You're offline"),
            Scene(id: "settings-delete-account+unconfirmed", faults: "auth.delete=unconfirmed",
                  reach: { app in
                      C.steps([
                          { Self.account(app) },
                          { Self.scrollTap(app, C.any(app, "settings.deleteAccount"), "Delete Account") },
                          { C.tap(app.alerts.buttons["Delete Account"].firstMatch, "alert Delete Account") },
                      ])
                  }, expect: "Couldn't confirm"),
            Scene(id: "settings-members-loading", faults: "auth.members=hang",
                  reach: { app in Self.settingsRow(app, label: "Manaflow") }, expect: "Loading members", hold: 0.8),
            Scene(id: "settings-members-failed", faults: "auth.members=fail",
                  reach: { app in Self.settingsRow(app, label: "Manaflow") }, expect: "Couldn't load the team's members"),
            Scene(id: "settings-members-pull", env: Self.ledger, faults: "auth.members=refresh=10",
                  reach: { app in
                      C.steps([
                          { Self.settingsRow(app, label: "Manaflow") },
                          { C.wait(C.label(app, contains: "Lawrence Chen"), "members loaded") },
                          { Self.pull(app) },
                      ])
                  }, hold: 0.5),
            Scene(id: "settings-copy-logs", faults: "settings.copylogs=slow=10",
                  reach: { app in Self.settingsRow(app, id: "settings.copyLogs") }, hold: 1),
            Scene(id: "app-locked", faults: "applock.auth=fail",
                  reach: { app in
                      // Settings → Require Face ID on, cmux to the background and back: it locks, and the owner
                      // check answers no, so the lock stays.
                      C.steps([
                          { C.tabBar(app, "Settings") },
                          { Self.flipFaceID(app) },
                          {
                              // The lock holds from the next time cmux leaves the screen.
                              XCUIDevice.shared.press(.home)
                              _ = app.wait(for: .runningBackground, timeout: 8)
                              Self.pause(1)
                              app.activate()
                              _ = app.wait(for: .runningForeground, timeout: 10)
                              return nil
                          },
                          { C.wait(C.any(app, "cmuxMobile.appLock"), "the lock screen") },
                      ])
                  }, expect: "cmux is locked", hold: 1,
                  after: { app in Self.faceIDOff(app) }),
        ])
    }

    @MainActor
    static func faceIDSwitch(_ app: XCUIApplication) -> XCUIElement {
        app.switches.matching(NSPredicate(format: "label CONTAINS[c] %@", "Require Face ID")).firstMatch
    }

    /// Settings → Require Face ID: its switch, tapped on the knob.
    @MainActor
    static func flipFaceID(_ app: XCUIApplication) -> String? {
        let toggle = faceIDSwitch(app)
        _ = toggle.waitForExistence(timeout: 6)
        if let miss = reveal(app, toggle, "Require Face ID switch") { return miss }
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        return nil
    }

    /// Leaves Require Face ID stored off: a fresh launch (pinned off) turns the switch on and off again.
    @MainActor
    static func faceIDOff(_ app: XCUIApplication) {
        app.terminate()
        app.launch()
        guard C.tabBar(app, "Settings") == nil, flipFaceID(app) == nil else { return }
        pause(0.6)
        _ = flipFaceID(app)
        pause(0.6)
    }

    // MARK: Settings: Devices, Connection, Terminal Sizing

    @MainActor
    func testSettingsDevicesConnection() {
        run([
            Scene(id: "devices-loading", faults: "devices.load=hang,macs.account=empty",
                  reach: { app in Self.settingsRow(app, id: "settings.devices") }, expect: "Loading…", hold: 0.6),
            Scene(id: "devices-empty", faults: "devices.load=empty",
                  reach: { app in Self.settingsRow(app, id: "settings.devices") }, expect: "Sign in to cmux on your Mac"),
            Scene(id: "devices-load-failed", faults: "devices.load=fail",
                  reach: { app in Self.settingsRow(app, id: "settings.devices") }, expect: "Couldn't load devices"),
            Scene(id: "devices-network-unavailable", faults: "devices.relay=off",
                  reach: { app in Self.settingsRow(app, id: "settings.devices") }, expect: "Connections outside this network"),
            Scene(id: "devices-pull", env: Self.ledger, faults: "devices.load=refresh=10",
                  reach: { app in
                      C.steps([
                          { Self.settingsRow(app, id: "settings.devices") },
                          { C.wait(C.label(app, contains: "Mac Studio"), "devices loaded") },
                          { Self.pull(app) },
                      ])
                  }, hold: 0.5),
            Scene(id: "devices-remove-failed", faults: "devices.remove=fail:2",
                  reach: { [unowned self] app in
                      C.steps([
                          { Self.settingsRow(app, id: "settings.devices") },
                          { C.swipeLeft(app.cells.containing(NSPredicate(format: "label CONTAINS %@", "Mac Studio")).firstMatch, "Mac Studio row") },
                          { C.tap(app.buttons["Remove"].firstMatch, "swipe Remove") },
                          { C.tap(app.alerts.buttons["Remove"].firstMatch, "alert Remove") },
                          { Self.pause(0.8); self.extraShot("devices-remove-failed", "removing"); return nil },
                      ])
                  }, expect: "Couldn't remove"),
            Scene(id: "devices-mac-offline-reason", faults: "macs.reasons=on",
                  reach: { app in Self.settingsRow(app, id: "settings.devices") }, expect: "Asleep"),
            Scene(id: "pair-scanner-camera",
                  reach: { [unowned self] app in
                      C.steps([
                          { Self.settingsRow(app, id: "settings.devices") },
                          { Self.scrollTap(app, C.any(app, "settings.scanMacCode"), "Scan QR row") },
                          {
                              // A fresh install asks for the camera: the sheet waits on the system's question.
                              let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
                              let isDeny = NSPredicate(format: "label IN %@", ["Don’t Allow", "Don't Allow"])
                              let inApp = app.buttons.matching(isDeny).firstMatch
                              let inBoard = springboard.buttons.matching(isDeny).firstMatch
                              for _ in 0..<12 {
                                  let deny = inApp.exists ? inApp : inBoard
                                  if deny.exists { self.extraShot("pair-scanner-camera", "asking"); deny.tap(); break }
                                  Self.pause(0.5)
                              }
                              return nil
                          },
                      ])
                  }, expect: "Camera access is off",
                  after: { app in app.resetAuthorizationStatus(for: .camera) }),
            Scene(id: "settings-relay-unavailable", faults: "devices.relay=off",
                  reach: { app in Self.settingsRow(app, label: "Connection") }, expect: "Relay unavailable"),
            Scene(id: "settings-tailscale-not-connected", env: ["CMUX_MOBILE_DEV_TAILSCALE": "off"],
                  reach: { app in
                      C.steps([
                          { Self.settingsRow(app, label: "Connection") },
                          { C.tap(C.any(app, "settings.transport.tailscale"), "Tailscale only choice") },
                      ])
                  }, expect: "Not connected",
                  after: { app in _ = C.tap(C.any(app, "settings.transport.wireguard"), "built-in choice") }),
        ])
    }

    @MainActor
    func testSettingsSizing() {
        run([
            Scene(id: "sizing-macs-loading", faults: "macs.account=loading",
                  reach: { app in Self.sizing(app) }, expect: "Loading Macs", hold: 0.6),
            Scene(id: "sizing-no-macs", faults: "macs.account=empty",
                  reach: { app in Self.sizing(app) }, expect: "No Macs."),
            Scene(id: "sizing-asking-mac", faults: "sizing.load=hang",
                  reach: { app in C.steps([{ Self.sizing(app) }, { C.tap(Self.labeled(app, "Mac Studio"), "Mac Studio row") }]) },
                  expect: "Asking the Mac", hold: 0.6),
            Scene(id: "sizing-failed", faults: "sizing.load=fail",
                  reach: { app in C.steps([{ Self.sizing(app) }, { C.tap(Self.labeled(app, "Mac Studio"), "Mac Studio row") }]) },
                  expect: "Try Again"),
        ])
    }

    // MARK: Settings → Plan (billing on)

    @MainActor
    func testSettingsBilling() {
        let free = ["CMUX_MOBILE_BILLING_DEMO": "free"]
        let buyPro: @MainActor (XCUIApplication) -> String? = { app in
            C.steps([{ Self.plans(app) }, { Self.scrollTap(app, C.any(app, "BillingOfferBuy.pro"), "Pro buy button") }, { Self.scrollDown(app) }])
        }
        run([
            Scene(id: "billing-loading", args: Self.billingArgs, env: free, faults: "billing.account=hang",
                  reach: { app in Self.plans(app) }, expectID: "BillingLoading", hold: 0.6),
            Scene(id: "billing-load-failed", args: Self.billingArgs, env: free, faults: "billing.account=fail",
                  reach: { app in Self.plans(app) }, expect: "Couldn't reach the App Store"),
            Scene(id: "billing-offers-loading", args: Self.billingArgs, env: free, faults: "billing.products=hang",
                  reach: { app in Self.plans(app) }, expectID: "BillingOffersLoading", hold: 0.6),
            Scene(id: "billing-offers-unavailable", args: Self.billingArgs, env: ["CMUX_MOBILE_BILLING_DEMO": "unavailable"],
                  reach: { app in Self.plans(app) }, expect: "Plans aren't available"),
            Scene(id: "billing-ineligible", args: Self.billingArgs, env: ["CMUX_MOBILE_BILLING_DEMO": "stripe"],
                  reach: { app in Self.plans(app) }, expect: "You subscribe on the web"),
            Scene(id: "billing-ineligible+team", args: Self.billingArgs, env: ["CMUX_MOBILE_BILLING_DEMO": "team"],
                  reach: { app in Self.plans(app) }, expect: "team admin manages billing"),
            Scene(id: "billing-purchase-progress", args: Self.billingArgs, env: free, faults: "billing.purchase=hang",
                  reach: buyPro, expect: "Completing your purchase", hold: 0.6),
            Scene(id: "billing-purchase-progress+restoring", args: Self.billingArgs, env: free, faults: "billing.restore=hang",
                  reach: { app in C.steps([{ Self.plans(app) }, { Self.scrollTap(app, C.any(app, "BillingRestore"), "Restore Purchases") }, { Self.scrollDown(app) }]) },
                  expect: "Restoring purchases", hold: 0.6),
            Scene(id: "billing-purchase-progress+pending", args: Self.billingArgs, env: free, faults: "billing.purchase=pending",
                  reach: buyPro, expect: "waiting for approval"),
            Scene(id: "billing-purchase-progress+awaiting-server", args: Self.billingArgs, env: free, faults: "billing.purchase=deferred",
                  reach: buyPro, expect: "as soon as cmux confirms"),
            Scene(id: "billing-restored-none", args: Self.billingArgs, env: free,
                  reach: { app in C.steps([{ Self.plans(app) }, { Self.scrollTap(app, C.any(app, "BillingRestore"), "Restore Purchases") }, { Self.scrollDown(app) }]) },
                  expect: "No active App Store subscription"),
        ])
    }

    @MainActor
    func testSettingsBillingFailures() {
        let free = ["CMUX_MOBILE_BILLING_DEMO": "free"]
        let buyPro: @MainActor (XCUIApplication) -> String? = { app in
            C.steps([{ Self.plans(app) }, { Self.scrollTap(app, C.any(app, "BillingOfferBuy.pro"), "Pro buy button") }, { Self.scrollDown(app) }])
        }
        run([
            Scene(id: "billing-failures", args: Self.billingArgs, env: free, faults: "billing.purchase=mismatch",
                  reach: buyPro, expect: "belongs to another cmux account"),
            Scene(id: "billing-failures+rejected", args: Self.billingArgs, env: free, faults: "billing.purchase=rejected",
                  reach: buyPro, expect: "can't apply this purchase"),
            Scene(id: "billing-failures+not-allowed", args: Self.billingArgs, env: free, faults: "billing.purchase=notallowed",
                  reach: buyPro, expect: "Purchases are turned off"),
            Scene(id: "billing-failures+unverified", args: Self.billingArgs, env: free, faults: "billing.purchase=unverified",
                  reach: buyPro, expect: "couldn't verify this purchase"),
            Scene(id: "billing-failures+store", args: Self.billingArgs, env: free, faults: "billing.purchase=store",
                  reach: buyPro, expect: "couldn't complete the request"),
            Scene(id: "billing-failures+network", args: Self.billingArgs, env: free, faults: "billing.purchase=network",
                  reach: buyPro, expect: "Couldn't reach the App Store"),
        ])
    }

    // MARK: Notifications (the content extension's long look, and the app's own notices)

    /// The springboard's element tree, kept with the frames (what the long look offered).
    @MainActor
    func keepTree(_ name: String) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let tree = XCTAttachment(string: springboard.debugDescription)
        tree.name = "tree-\(name)"
        tree.lifetime = .keepAlways
        add(tree)
    }

    /// The app posts a synthetic permission push (the DEBUG service-extension stand-in), goes home, and the
    /// notification's long look (the content extension) is opened from Notification Center.
    @MainActor
    static func longLook(_ app: XCUIApplication) -> String? {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        // The permission question: iOS 27 lists it in the app's own tree (as it does the camera's), older ones in
        // the springboard's.
        let isAllow = NSPredicate(format: "label == 'Allow'")
        let inApp = app.buttons.matching(isAllow).firstMatch
        let inBoard = springboard.buttons.matching(isAllow).firstMatch
        for _ in 0..<20 {
            if inApp.exists { inApp.tap(); break }
            if inBoard.exists { inBoard.tap(); break }
            pause(0.5)
        }
        pause(3)
        XCUIDevice.shared.press(.home)
        pause(2)
        let top = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.005))
        top.press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.6)))
        pause(2)
        let match = NSPredicate(format: "label CONTAINS[c] %@", "Claude Code")
        var platter = springboard.descendants(matching: .any).matching(identifier: "NotificationShortLookView").matching(match).firstMatch
        if !platter.waitForExistence(timeout: 6) {
            let stack = springboard.buttons.matching(identifier: "ListCell").matching(NSPredicate(format: "label != ''")).firstMatch
            if stack.exists { stack.tap(); pause(2) }
            platter = platter.waitForExistence(timeout: 4) ? platter : springboard.buttons.matching(identifier: "ListCell").matching(match).firstMatch
        }
        let card = springboard.descendants(matching: .any).matching(identifier: "cmux.push.approval").firstMatch
        // A held press on the platter's middle (a short or moving one reads as a swipe and shows Open).
        func hold(_ element: XCUIElement) -> Bool {
            for seconds in [2.0, 3.0] {
                guard element.exists else { return false }
                element.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5)).press(forDuration: seconds)
                if card.waitForExistence(timeout: 5) { return true }
            }
            return false
        }
        if platter.waitForExistence(timeout: 4), hold(platter) { return nil }
        // Not opened from the list: cmux in front posts it again as a banner, which is held, then pulled down.
        XCUIDevice.shared.press(.home)
        pause(1)
        app.terminate()
        app.launch()
        let banner = springboard.descendants(matching: .any).matching(identifier: "NotificationShortLookView").matching(match).firstMatch
        guard banner.waitForExistence(timeout: 20) else { return "no permission notification (Notification Center or banner)" }
        if hold(banner) { return nil }
        if banner.exists {
            banner.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                .press(forDuration: 0.6, thenDragTo: banner.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 6.0)),
                       withVelocity: .slow, thenHoldForDuration: 1.0)
        }
        return card.waitForExistence(timeout: 10) ? nil : "the long look shows no approval card"
    }

    /// The approval card's own Deny (the system action below it is a Deny too). The card's buttons carry the
    /// card's identifier in the springboard's tree, their own one elsewhere.
    @MainActor
    static func cardDeny(_ springboard: XCUIApplication) -> XCUIElement {
        let own = springboard.descendants(matching: .any)["cmux.push.option.deny"].firstMatch
        if own.exists { return own }
        return springboard.buttons.matching(NSPredicate(format: "identifier == 'cmux.push.approval' AND label == 'Deny'")).firstMatch
    }

    /// Waits (briefly, polling) for the long look's card to show `text`: the card says it a moment before cmux opens.
    @MainActor
    static func cardSays(_ springboard: XCUIApplication, _ text: String) -> String? {
        let el = springboard.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", text)).firstMatch
        for _ in 0..<40 {
            if el.exists { return nil }
            pause(0.1)
        }
        return "the card never said '\(text)'"
    }

    @MainActor
    func testNotifications() {
        let push = ["CMUX_MOBILE_DEV_SERVICE_PUSH": ApprovalNotificationCaptureUITests.permissionPush()]
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        run([
            // The card's own Deny: the extension hands the reply to cmux and says so while cmux opens.
            Scene(id: "notif-content-sending", env: push, faults: "push.account=mock,push.open=slow=4",
                  reach: { [unowned self] app in
                      if let miss = Self.longLook(app) { self.keepTree("content-sending-miss"); return miss }
                      self.keepTree("content-sending-longlook")
                      let deny = Self.cardDeny(springboard)
                      guard deny.exists else { return "no Deny on the approval card" }
                      deny.tap()
                      return Self.cardSays(springboard, "Opening cmux to send")
                  }, hold: 0),
            // The hand-over to cmux fails (`push.handover=fail`, left in the App Group for the extension): the
            // card says so in its own words, then opens cmux.
            Scene(id: "notif-content-failure", env: push, faults: "push.account=mock,push.handover=fail,push.open=slow=4",
                  reach: { [unowned self] app in
                      if let miss = Self.longLook(app) { self.keepTree("content-failure-miss"); return miss }
                      let deny = Self.cardDeny(springboard)
                      guard deny.exists else { return "no Deny on the approval card" }
                      deny.tap()
                      return Self.cardSays(springboard, "Couldn't hand this to cmux")
                  }, hold: 0),
            // The long look's system Deny (a background action): cmux in mock mode has no way to the Mac, so the
            // reply is not sent and cmux posts its own notice with Retry.
            Scene(id: "notif-reply-not-sent", env: push, faults: "push.account=mock",
                  reach: { [unowned self] app in
                      if let miss = Self.longLook(app) { return miss }
                      let system = springboard.buttons.matching(NSPredicate(format: "label == 'Deny' AND identifier != 'cmux.push.option.deny' AND identifier != 'cmux.push.approval'")).firstMatch
                      guard system.waitForExistence(timeout: 4) else { self.keepTree("reply-not-sent-no-action"); return "no system Deny action" }
                      system.tap()
                      let notice = springboard.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", "Couldn't reach")).firstMatch
                      if notice.waitForExistence(timeout: 20) { return nil }
                      // Not as a banner: Notification Center lists it.
                      let top = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.005))
                      top.press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.6)))
                      if notice.waitForExistence(timeout: 8) { return nil }
                      self.keepTree("reply-not-sent-miss")
                      return "no Couldn't reach notice"
                  }, hold: 0.5),
        ])
    }
}
