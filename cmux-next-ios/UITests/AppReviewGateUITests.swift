import XCTest

/// App Review before Apple: the reviewer's path through the NEXT iOS app
/// (CmuxMobileApp), walked by a machine on iPhone, native iPad and, when the
/// simulator has it, iPhone Duo, against the commit that is about to be
/// submitted.
///
/// It runs on a Debug build with the app's mock account
/// (`CMUX_MOBILE_MOCK_AUTH`, DEBUG only): a reviewer signs in to a live
/// account, which XCUITest cannot, so the mock stands in for it. The gate
/// builds with `CMUX_MOBILE_APPLE_SIGN_IN=YES`, as the App Store
/// configurations do, so the sign-in screen is the one a reviewer sees.
///
/// Every past rejection is a test here or a rule in
/// `cmux-next-ios/scripts/app_review_gate.py` (`cmux-next-ios/AppStoreReview/rejection-history.json`
/// maps each one). Screenshots of each step are kept in the result bundle and
/// exported to the gate's artifact for a person to review.
///
/// The dead-control walk is the detector for "the button did nothing"
/// (2.1(a), 2026-11-07): on each screen it taps every enabled, hittable
/// control from a fresh launch of that screen and requires a visible change:
/// navigation, a sheet, an alert, a state change, or the app handing off to
/// another app (a link). An option that is already selected is skipped, since
/// choosing it again changes nothing on purpose. What XCUITest cannot judge
/// is printed as a `GATE-NOTE` line, which the report lists as a warning, so
/// a gap never reads as a pass.
final class AppReviewGateUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = true
    }

    // MARK: - Sign-in

    /// A signed-out fresh launch opens on sign-in with Sign in with Apple
    /// first (4.8), and every provider responds: Apple, Google and GitHub
    /// sign the mock account in, and email opens its sheet and takes a code.
    @MainActor
    func testSignInOffersAppleAndEveryProviderResponds() throws {
        let providers = ["Continue with Apple", "Continue with Google", "Continue with GitHub"]
        for provider in providers {
            let app = launch(signedIn: false)
            let button = app.buttons[provider]
            XCTAssertTrue(button.waitForExistence(timeout: 20),
                          "a signed-out launch must offer \(provider); on screen: \(onScreen(app))")
            if provider == providers[0] { capture("signin-01-welcome", app) }
            guard button.exists else {
                app.terminate()
                continue
            }
            tapWhenReady(button, in: app)
            XCTAssertTrue(waitForSignedIn(app, timeout: 15),
                          "\(provider) must sign in (mock account); on screen: \(onScreen(app))")
            capture("signin-02-\(provider.split(separator: " ").last ?? "")", app)
            app.terminate()
        }

        // Email: the sheet opens on its code step and the mock code signs in.
        let app = launch(signedIn: false, arguments: ["-cmux-mobile-email", "reviewer@example.com"])
        defer { app.terminate() }
        let field = app.textFields["Code"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 20), "email sign-in must reach its code step; on screen: \(onScreen(app))")
        _ = app.keyboards.firstMatch.waitForExistence(timeout: 5)
        // A fresh simulator covers its first letter keyboard with the "slide to type" tip.
        let tip = app.buttons["Continue"].firstMatch
        if tip.waitForExistence(timeout: 2) { tip.tap() }
        capture("signin-03-email-code", app)
        field.typeText("424242")
        XCTAssertTrue(waitForSignedIn(app, timeout: 15), "the email code must sign in; on screen: \(onScreen(app))")
        // Live Apple, Google and GitHub sheets are outside the app and need a
        // real account; the mock judges that each button acts, not the sheet.
        gateNote("signin-live-unjudged",
                 "the provider sheets themselves (Apple ID, Google, GitHub web sign-in) need live accounts; the mock account judged that each button signs in")
    }

    /// Sign-in: every control does something (the email sheet, a provider,
    /// a link).
    @MainActor
    func testSignInHasNoDeadControls() throws {
        let dead = walkControls(screen: "sign-in", reach: {
            let app = self.launch(signedIn: false)
            XCTAssertTrue(app.buttons["Continue with email"].waitForExistence(timeout: 20),
                          "sign-in must show; on screen: \(self.onScreen(app))")
            return app
        })
        XCTAssertTrue(dead.isEmpty, "dead controls on sign-in: \(dead.joined(separator: "; "))")
    }

    // MARK: - Onboarding

    /// The first run after sign-in, with no Mac: setup's team, Connect your
    /// Mac and notifications pages each offer a way on, and they end on Chief
    /// (2.1(a)/(b), 2026-11-07: no way past the connect page).
    @MainActor
    func testOnboardingHasAWayForwardWithoutAMac() throws {
        // The mock space has an online Mac that allows the phone, so its Connect your Mac says
        // Continue (PairMacCallToAction, #73735). The reviewer has no Mac: none in the space.
        let app = launch(setupComplete: false, arguments: ["-cmux-mobile-setup-no-mac"])
        defer { app.terminate() }
        var seen: [String] = []
        for step in 0..<10 {
            if app.shellMarker.exists { break }
            // Each tap pushes the next page; the tapped page's controls stay in the tree while it
            // slides out, so wait for them to leave before looking again (a second tap on the
            // intro's Continue mid-push found nothing and failed the gate).
            if app.buttons["setup.intro.continue"].exists {
                seen.append("intro")
                capture("onboarding-\(step)-intro", app)
                app.leaveIntro()
                _ = app.buttons["setup.intro.continue"].waitForNonExistence(timeout: 5)
            } else if app.scrollViews["setup.teams.choose"].exists, app.buttons["Manaflow"].exists {
                seen.append("team")
                capture("onboarding-\(step)-team", app)
                app.buttons["Manaflow"].tap()
                _ = app.scrollViews["setup.teams.choose"].waitForNonExistence(timeout: 5)
            } else if app.buttons["setup.pair-mac.cta"].exists {
                seen.append("pair-mac")
                capture("onboarding-\(step)-pair-mac", app)
                XCTAssertEqual(app.buttons["setup.pair-mac.cta"].label, "Not now",
                               "with no Mac online, Connect your Mac must offer Not now")
                app.buttons["setup.pair-mac.cta"].tap()
                _ = app.buttons["setup.pair-mac.cta"].waitForNonExistence(timeout: 5)
            } else if app.buttons["Not now"].exists {
                seen.append("notifications")
                capture("onboarding-\(step)-notifications", app)
                app.buttons["Not now"].tap()
                _ = app.buttons["Not now"].waitForNonExistence(timeout: 5)
            } else {
                // The team page's button, not its scroll view: the page can show before its
                // teams load, and waiting on the page alone would spend a pass.
                _ = waitForAny([app.shellMarker, app.buttons["Manaflow"],
                                app.buttons["setup.pair-mac.cta"], app.buttons["Not now"],
                                app.buttons["setup.intro.continue"]], timeout: 10)
            }
        }
        XCTAssertTrue(app.shellMarker.waitForExistence(timeout: 10),
                      "onboarding must end on Chief without a Mac (pages seen: \(seen)); on screen: \(onScreen(app))")
        if !seen.contains("pair-mac") {
            gateNote("onboarding-pair-mac-unjudged", "setup showed no Connect your Mac page with the mock account (pages seen: \(seen))")
        }
    }

    /// Onboarding: every control on its first pages does something. Sign out
    /// ends the session, so it is not tapped.
    @MainActor
    func testOnboardingHasNoDeadControls() throws {
        let dead = walkControls(screen: "onboarding", reach: {
            let app = self.launch(setupComplete: false)
            XCTAssertTrue(self.waitForAny([app.buttons["setup.intro.continue"], app.scrollViews["setup.teams.choose"],
                                           app.buttons["setup.pair-mac.cta"]], timeout: 20),
                          "onboarding must show; on screen: \(self.onScreen(app))")
            return app
        }, skip: ["setup.sign-out", "Sign out", "Sign Out"])
        XCTAssertTrue(dead.isEmpty, "dead controls in onboarding: \(dead.joined(separator: "; "))")
    }

    // MARK: - Chief

    /// Signed in with no Mac, the reviewer lands on the Chief tab, whose root is Chief's
    /// conversation with its message box (the 2026-10 and 2026-11-07 rejections: features
    /// unreachable without a Mac). The shots keep their `home-` names so the gate's screen diff
    /// pairs them with the Home tab's before it became Chief (2026-12-06). The method keeps its
    /// name: AppStoreReview's common-rejections.json and rejection-history.json name it as the
    /// detector, and the gate's lint blocks a detector that is gone.
    @MainActor
    func testSignedInReviewerReachesHomeWithoutAMac() throws {
        let app = launch(arguments: ["-cmux-mobile-tab", "chief"])
        defer { app.terminate() }
        XCTAssertTrue(app.shellMarker.waitForExistence(timeout: 30), "the shell must show; on screen: \(onScreen(app))")
        let chiefTab = app.shellTab("Chief")
        XCTAssertTrue(chiefTab.exists, "the tab bar must have Chief")
        XCTAssertTrue(chiefTab.isSelected, "a launch on Chief must show Chief")
        XCTAssertFalse(app.shellTab("Home").exists, "the first tab is Chief now, never Home")
        capture("home-01", app)
        // Feed is hidden as v1 ships (FeedGate, 2026-12-03): judged only when the build shows it.
        for tab in ["Workspaces", "Feed", "Settings", "Chief"] {
            let button = app.shellTab(tab)
            if tab == "Feed", !button.exists { continue }
            XCTAssertTrue(button.exists, "the tab bar must have \(tab); on screen: \(onScreen(app))")
            guard button.exists else { continue }
            button.tap()
            XCTAssertTrue(button.isSelected, "\(tab) must open when tapped")
            capture("home-02-tab-\(tab)", app)
        }
        XCTAssertTrue(app.textViews["conversation.composer.text"].waitForExistence(timeout: 20),
                      "the Chief tab must show Chief's conversation with no Mac paired; on screen: \(onScreen(app))")
    }

    /// The Chief tab opens on Chief's conversation and a message sends; with the mock Chief a
    /// reply shows.
    @MainActor
    func testChiefOpensAndAMessageSendsWithAReply() throws {
        // The reviewer has not agreed to Chief's AI sharing yet (5.1.2(i)): the first send asks.
        let unasked = ["-cmuxMobile.chief.aiSharingConsent", "NO"]
        let app = launch(arguments: ["-cmux-mobile-tab", "chief"] + unasked)
        defer { app.terminate() }
        let field = app.textViews["conversation.composer.text"]
        XCTAssertTrue(field.waitForExistence(timeout: 20), "Chief must open with a message box; on screen: \(onScreen(app))")
        capture("chief-01-open", app)
        guard field.exists else { return }
        // A message is judged by itself, never by a count of cells: the
        // transcript is a collection view, whose cells are only the rows on
        // screen, and the keyboard that comes up for the draft takes half of
        // that screen, so the count can fall while a message is added.
        let messages = app.cells.matching(NSPredicate(format: "identifier BEGINSWITH %@", "conversation.message."))
        // The seeded history settles before the send.
        _ = messages.firstMatch.waitForExistence(timeout: 10)
        let draft = "App Review check: hello"
        field.tap()
        field.typeText(draft)
        let send = app.buttons["conversation.composer.send"]
        XCTAssertTrue(send.waitForExistence(timeout: 5), "Chief must have a Send button")
        XCTAssertTrue(send.isEnabled, "Send must be enabled with a draft")
        send.tap()
        // 5.1.2(i): before anything goes to an AI provider, Chief names the providers and
        // asks; Agree and Send sends the draft.
        let consent = app.alerts.firstMatch
        XCTAssertTrue(consent.waitForExistence(timeout: 5),
                      "the first send to Chief must ask to share with the AI providers (5.1.2(i)); on screen: \(onScreen(app))")
        if consent.exists {
            let text = consent.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " ")
            // The mock Chief reports Chief's default engine, Claude Code: the question names its company.
            XCTAssertTrue(text.contains("Anthropic"),
                          "the AI sharing question must name the provider of Chief's engine (5.1.2(i)); it says: \(text)")
            // v1 shows no Cloud anywhere: the question must not send the reviewer looking for one.
            XCTAssertFalse(text.localizedCaseInsensitiveContains("cloud"),
                           "the AI sharing question must not name cmux Cloud (hidden in v1); it says: \(text)")
            capture("chief-01b-ai-consent", app)
            let agree = consent.buttons["Agree and Send"]
            XCTAssertTrue(agree.exists, "the AI sharing question must offer Agree and Send; buttons: \(consent.buttons.allElementsBoundByIndex.map(\.label))")
            XCTAssertTrue(consent.buttons["Not Now"].exists, "the AI sharing question must offer Not Now")
            if agree.exists { agree.tap() }
        }
        let mine = messages.matching(NSPredicate(format: "label CONTAINS %@", draft)).firstMatch
        XCTAssertTrue(mine.waitForExistence(timeout: 10),
                      "the sent message must show; app alert: \(app.alerts.firstMatch.exists ? app.alerts.firstMatch.label : "none"); transcript: \(transcript(messages)); on screen: \(onScreen(app))")
        capture("chief-02-sent", app)
        // The mock Chief reads, types, then replies within about 4 s: a
        // message from Chief below the one sent.
        let fromChief = messages.matching(NSPredicate(format: "label BEGINSWITH %@", "Chief"))
        let replied = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard mine.exists else { return false }
            let sentBottom = mine.frame.maxY
            return fromChief.allElementsBoundByIndex.contains { $0.exists && $0.frame.minY >= sentBottom - 1 }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [replied], timeout: 20), .completed,
                       "Chief's reply must show after a send (mock Chief); transcript: \(transcript(messages)); on screen: \(onScreen(app))")
        capture("chief-03-reply", app)
        gateNote("chief-live-reply-unjudged", "the reply came from the mock Chief; a live Chief reply needs the reviewer's live account")
    }

    /// The Chief tab: every control of its chrome does something (Teams, the header, its "…"
    /// menu, the tab bar). The conversation's messages and message box are judged by their own
    /// suites (a tap on a message is meant to do nothing, as in Messages). The method keeps its
    /// Home name: AppStoreReview's detectors name it (the gate's lint blocks one that is gone).
    @MainActor
    func testHomeHasNoDeadControls() throws {
        let dead = walkControls(screen: "home", reach: {
            let app = self.launch(arguments: ["-cmux-mobile-tab", "chief"])
            XCTAssertTrue(app.shellMarker.waitForExistence(timeout: 30), "the shell must show; on screen: \(self.onScreen(app))")
            return app
        }, skipPrefixes: ["conversation.message.", "conversation.composer."])
        XCTAssertTrue(dead.isEmpty, "dead controls on the Chief tab: \(dead.joined(separator: "; "))")
    }

    // MARK: - Settings

    /// Settings: every control does something. Sign out, Delete Account and
    /// Remove This iPhone end the session or the account, so the walk does not
    /// tap them; Delete Account is judged on its own below.
    @MainActor
    func testSettingsHaveNoDeadControls() throws {
        let destructive: Set<String> = ["settings.logout", "settings.deleteAccount", "settings.removeThisPhone",
                                        "settings.developer.mock", "Quit to apply"]
        let settings: () -> XCUIApplication = {
            let app = self.launch(arguments: ["-cmux-mobile-tab", "settings"])
            XCTAssertTrue(app.shellTab("Settings").waitForExistence(timeout: 30),
                          "Settings must show; on screen: \(self.onScreen(app))")
            return app
        }
        // The walk taps what is on screen, so Settings is walked at the top
        // and again scrolled to the bottom.
        var dead = walkControls(screen: "settings", reach: settings, skip: destructive)
        dead += walkControls(screen: "settings-bottom", reach: {
            let app = settings()
            for _ in 0..<6 { self.surface(app).swipeUp(velocity: .fast) }
            return app
        }, skip: destructive)
        dead += walkControls(screen: "settings-account", reach: {
            let app = self.launch(arguments: ["-cmux-mobile-tab", "settings", "-cmux-mobile-settings-page", "account"])
            XCTAssertTrue(app.buttons["settings.deleteAccount"].waitForExistence(timeout: 30),
                          "Account must show; on screen: \(self.onScreen(app))")
            return app
        }, skip: ["settings.logout", "settings.deleteAccount"])
        // The root's rows push pages; the switches and pickers the root used to hold sit on these.
        // Developer shows only where the build offers it (DEBUG), so its page is not required.
        for (page, title, required) in [("general", "General", true), ("appearance", "Appearance", true),
                                        ("privacy", "Privacy & Security", true), ("developer", "Developer", false)] {
            dead += walkControls(screen: "settings-\(page)", reach: {
                let app = self.launch(arguments: ["-cmux-mobile-tab", "settings", "-cmux-mobile-settings-page", page])
                let shown = app.navigationBars[title].waitForExistence(timeout: 30)
                if required { XCTAssertTrue(shown, "\(title) must show; on screen: \(self.onScreen(app))") }
                return app
            }, skip: destructive)
        }
        XCTAssertTrue(dead.isEmpty, "dead controls in Settings: \(dead.joined(separator: "; "))")
    }

    /// Delete Account is in the app (5.1.1(v)) and asks before it deletes.
    /// The gate never confirms it.
    @MainActor
    func testDeleteAccountAsksAndIsNotTappedThrough() throws {
        let app = launch(arguments: ["-cmux-mobile-tab", "settings", "-cmux-mobile-settings-page", "account"])
        defer { app.terminate() }
        let delete = app.buttons["settings.deleteAccount"]
        scrollTo(delete, in: app)
        XCTAssertTrue(delete.waitForExistence(timeout: 30),
                      "Settings > Account must offer Delete Account (5.1.1(v)); on screen: \(onScreen(app))")
        guard delete.exists else { return }
        delete.tap()
        let ask = app.staticTexts["Delete your cmux account?"]
        XCTAssertTrue(ask.waitForExistence(timeout: 5), "Delete Account must ask before it deletes; on screen: \(onScreen(app))")
        capture("settings-delete-account-asks", app)
        // Cancel, never the destructive button.
        let cancel = app.buttons["Cancel"].firstMatch
        if cancel.exists {
            cancel.tap()
        } else {
            surface(app).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1)).tap()
        }
        XCTAssertTrue(ask.waitForNonExistence(timeout: 5), "the deletion dialog must close on Cancel")
        XCTAssertTrue(delete.exists, "cancelling must leave the account in place")
        gateNote("delete-account-unconfirmed", "Delete Account was not confirmed (it would delete the account); the deletion itself is unjudged")
    }

    // MARK: - Hostile conditions

    /// Camera denied: Scan QR on your Mac must explain and offer a way on,
    /// never do nothing (the 2026-11-07 Scan Pairing Code rejection's class).
    @MainActor
    func testScanWithCameraDeniedExplainsInsteadOfDoingNothing() throws {
        let app = XCUIApplication()
        app.resetAuthorizationStatus(for: .camera)
        addUIInterruptionMonitor(withDescription: "camera") { alert in
            Self.tapDontAllow(in: alert)
        }
        let launched = launch(app: app, arguments: ["-cmux-mobile-tab", "settings", "-cmux-mobile-settings-page", "devices"])
        defer { launched.terminate() }
        let scan = launched.buttons["settings.scanMacCode"]
        guard scan.waitForExistence(timeout: 20) else {
            gateNote("scan-unjudged", "Settings > Devices showed no Scan QR on your Mac with the mock account, so the camera-denied path was not walked")
            return
        }
        scan.tap()
        // One tap on the camera alert's Don't Allow. On the Xcode 27.2 iPad simulator the
        // alert's tree matches that label more than once, so a bare `springboard.buttons[label]`
        // fails "Multiple matching elements found" (every such gate run since 2026-12-07, run
        // 47879734375). Look only inside the camera alert and tap its hittable match.
        if !Self.dismissCameraAlert(XCUIApplication(bundleIdentifier: "com.apple.springboard")) {
            launched.tap() // no alert reached: a touch sets off the interruption monitor above
        }
        let explained = launched.staticTexts["Camera access is off"]
        XCTAssertTrue(explained.waitForExistence(timeout: 8),
                      "Scan with the camera denied must explain; on screen: \(onScreen(launched))")
        XCTAssertTrue(launched.buttons["Open Settings"].exists, "the camera-denied page must offer Open Settings")
        capture("hostile-01-camera-denied", launched)
    }

    /// Taps Don't Allow on the camera permission alert, if one comes within 4 s. Only the camera
    /// alert (TCC's `kTCCServiceCamera-alert`, or an alert that names the camera) is looked at, so
    /// another system alert's Don't Allow is never tapped.
    @MainActor
    static func dismissCameraAlert(_ springboard: XCUIApplication) -> Bool {
        let camera = springboard.alerts.matching(NSPredicate(
            format: "identifier == %@ OR label CONTAINS[c] %@", "kTCCServiceCamera-alert", "camera"
        )).firstMatch
        guard camera.waitForExistence(timeout: 4) else { return false }
        return tapDontAllow(in: camera)
    }

    /// Taps the first hittable Don't Allow (either apostrophe) inside `alert`: the iPad tree can
    /// hold the label more than once, and only one of them is the button a finger reaches.
    @MainActor
    @discardableResult
    static func tapDontAllow(in alert: XCUIElement) -> Bool {
        for label in ["Don’t Allow", "Don't Allow"] {
            let matches = alert.buttons.matching(NSPredicate(format: "label == %@", label)).allElementsBoundByIndex
            guard let button = matches.first(where: \.isHittable) ?? matches.first else { continue }
            button.tap()
            return true
        }
        return false
    }

    /// Rotation with Chief open and an unsent draft: the conversation, the
    /// draft and the layout survive every size-class change, and nothing lands
    /// outside the window. Then Settings. XCUITest cannot fold a simulator,
    /// so on iPhone Duo the fold itself is a GATE-NOTE.
    @MainActor
    func testSizeClassChangesKeepStateAndLayout() throws {
        var app = launch(arguments: ["-cmux-mobile-demo", "chief-open"])
        defer {
            XCUIDevice.shared.orientation = .portrait
            app.terminate()
        }
        let orientations: [UIDeviceOrientation] = [.landscapeLeft, .portrait, .landscapeRight, .portrait]
        let field = app.textViews["conversation.composer.text"]
        XCTAssertTrue(field.waitForExistence(timeout: 20), "Chief must open; on screen: \(onScreen(app))")
        let draft = "size class draft"
        if field.exists {
            field.tap()
            field.typeText(draft)
        }
        for (step, orientation) in orientations.enumerated() {
            XCUIDevice.shared.orientation = orientation
            _ = field.waitForExistence(timeout: 2)
            capture("size-chief-\(step)-\(orientation.rawValue)", app)
            XCTAssertTrue(field.exists, "Chief must survive a size change (step \(step)); on screen: \(onScreen(app))")
            XCTAssertTrue((field.value as? String)?.contains(draft) == true,
                          "the draft must survive a size change (step \(step)), got \(String(describing: field.value))")
            assertNothingOffscreen(app, step: "size-chief-\(step)")
        }

        XCUIDevice.shared.orientation = .portrait
        app.terminate()
        app = launch(arguments: ["-cmux-mobile-tab", "settings"])
        let settingsTab = app.shellTab("Settings")
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 30), "Settings must open; on screen: \(onScreen(app))")
        for (step, orientation) in orientations.enumerated() {
            XCUIDevice.shared.orientation = orientation
            _ = settingsTab.waitForExistence(timeout: 2)
            capture("size-settings-\(step)-\(orientation.rawValue)", app)
            XCTAssertTrue(settingsTab.exists && settingsTab.isSelected,
                          "Settings must survive a size change (step \(step)); on screen: \(onScreen(app))")
            assertNothingOffscreen(app, step: "size-settings-\(step)")
        }

        // UIDevice.name is generic since iOS 16; the simulator names itself.
        let device = ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] ?? ""
        if device.localizedCaseInsensitiveContains("Duo") {
            gateNote("fold-unjudged", "XCUITest cannot fold the simulator; fold and unfold were not walked on \(device)")
        }
        if isIPad {
            gateNote("ipad-multitasking-unjudged",
                     "XCUITest cannot drive Split View or Stage Manager; the native iPad app was judged in its default full-size window")
        }
    }

    /// The largest accessibility text size: sign-in and Settings keep every
    /// control on screen and reachable. (Leo, 2026-11-10: anticipate Dynamic
    /// Type sizes and dark mode.)
    @MainActor
    func testLargestTextSizeKeepsEveryControlReachable() throws {
        let xxxl = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        var app = launch(signedIn: false, arguments: xxxl)
        let email = app.buttons["Continue with email"]
        XCTAssertTrue(email.waitForExistence(timeout: 20), "sign-in must show; on screen: \(onScreen(app))")
        capture("type-xxxl-signin", app)
        // The screen the reviewer first sees, before any scroll.
        assertNothingOffscreen(app, step: "type-xxxl-signin")
        for label in ["Continue with Apple", "Continue with Google", "Continue with GitHub", "Continue with email"] {
            let button = app.buttons[label]
            scrollTo(button, in: app)
            XCTAssertTrue(button.exists && button.isHittable, "\(label) must stay reachable at the largest text size")
        }
        assertNothingOffscreen(app, step: "type-xxxl-signin")
        app.terminate()

        app = launch(arguments: xxxl + ["-cmux-mobile-tab", "settings"])
        defer { app.terminate() }
        XCTAssertTrue(app.shellMarker.waitForExistence(timeout: 30), "Settings must open; on screen: \(onScreen(app))")
        capture("type-xxxl-settings", app)
        assertNothingOffscreen(app, step: "type-xxxl-settings")
        let logout = app.buttons["settings.logout"]
        scrollTo(logout, in: app)
        XCTAssertTrue(logout.exists && logout.isHittable, "Sign out must stay reachable at the largest text size")
        capture("type-xxxl-settings-bottom", app)
    }

    // MARK: - Dead-control walker

    /// Taps every enabled, hittable control on a screen, each from the screen
    /// as `reach()` leaves it, and returns the ones that changed nothing.
    ///
    /// Each control starts from that same screen: the walk first tries to go
    /// back to it in the running app (`returnToStart`) and relaunches only
    /// when the whole element tree, frames included, does not match. A
    /// relaunch per control cost Settings 38 launches and about 10 of the
    /// walk's 18 minutes on iPhone (run 43652999096).
    @MainActor
    private func walkControls(
        screen: String,
        reach: () -> XCUIApplication,
        skip: Set<String> = [],
        skipPrefixes: [String] = [],
        limit: Int = 40
    ) -> [String] {
        var app = reach()
        let controls = controlKeys(in: app).filter { control in
            !skip.contains(control.key) && !skip.contains(control.label)
                && !skipPrefixes.contains { control.key.hasPrefix($0) }
        }
        capture("walk-\(screen)-start", app)
        var start = startPoint(app)
        var launches = 1
        var returned = 0
        // A screen whose tree never settles back (a clock, a live count)
        // stops trying after two misses that cost time and relaunches, as
        // the walk did before.
        var misses = 0
        // The switch the last tap flipped, if it was one, and its value before: flipping it back
        // is a way back, and the walk never leaves one flipped when the app goes away.
        var flipped: XCUIElement?
        var flippedFrom: String?
        var dead: [String] = []
        var disabledWithoutReason: [String] = []
        for (offset, control) in controls.prefix(limit).enumerated() {
            if offset > 0 {
                let back = misses < 2 ? returnToStart(start, in: app, skip: skip, flipBack: flipped) : nil
                if back == true {
                    returned += 1
                    misses = 0
                } else {
                    if back == false { misses += 1 }
                    unflip(flipped, to: flippedFrom, in: app)
                    app.terminate()
                    app = reach()
                    start = startPoint(app)
                    launches += 1
                }
                flipped = nil
                flippedFrom = nil
            }
            let target = resolve(control, in: app)
            guard target.exists else { continue }
            if !target.isEnabled {
                let reason = (target.value as? String).map { !$0.isEmpty } ?? false
                if !reason && target.label.isEmpty {
                    disabledWithoutReason.append(control.key)
                }
                continue
            }
            guard target.isHittable else { continue }
            // Choosing the option that is already chosen (the selected tab, a
            // checked picker row) changes nothing on purpose; its siblings are
            // what the walk judges.
            if target.isSelected { continue }
            scrollClearOfTabBar(target, in: app)
            let before = signature(app)
            let valueBefore = target.value as? String
            tapLikeAPerson(target, type: control.type)
            if control.type == .switch {
                flipped = target
                flippedFrom = valueBefore
            }
            // A link that opens Safari can take several seconds on a cold
            // simulator; only a control that stays dead pays the full wait.
            let changed = waitForChange(from: before, in: app, timeout: 10)
            if !changed {
                dead.append("\(screen): \(control.key)")
                capture("walk-\(screen)-DEAD-\(control.key)", app)
            }
        }
        if controls.count > limit {
            gateNote("walk-\(screen)-truncated", "\(screen) has \(controls.count) controls; the walk tapped the first \(limit)")
        }
        print("WALK-STATS \(screen): \(min(controls.count, limit)) controls, \(launches) launches, \(returned) back without a relaunch")
        unflip(flipped, to: flippedFrom, in: app)
        app.terminate()
        if !disabledWithoutReason.isEmpty {
            // A disabled control with no stated reason reads as broken to a
            // reviewer. Reported, not failed: some are legitimately idle.
            let note = XCTAttachment(string: disabledWithoutReason.joined(separator: "\n"))
            note.name = "walk-\(screen)-disabled-without-reason"
            note.lifetime = .keepAlways
            add(note)
        }
        return dead
    }

    /// The app saves a switch's choice, so a switch the walk flipped and left would carry into
    /// every later launch, in this test and the ones after it. Require Face ID is the Privacy
    /// page's last control since Settings became a page per section (#84827): the walk flipped
    /// it on, the app went away before any way back, and each later signed-in launch opened
    /// behind the app lock, so Workspaces and Settings did not open on tap, a provider's
    /// sign-in did not show the shell and the composer took no keyboard focus (iPhone and iPad,
    /// 7 blockers in run 49824289109). Before the app goes away, the walk sets the switch back
    /// to the value it found, as a person trying a switch would.
    @MainActor
    private func unflip(_ flipped: XCUIElement?, to value: String?, in app: XCUIApplication) {
        guard let flipped, let value, app.state == .runningForeground, flipped.exists,
              (flipped.value as? String) != value else { return }
        if !flipped.isHittable { scrollClearOfTabBar(flipped, in: app) }
        guard flipped.isHittable else { return }
        tapLikeAPerson(flipped, type: .switch)
        let deadline = Date().addingTimeInterval(5)
        while (flipped.value as? String) != value, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        XCTAssertEqual(flipped.value as? String, value,
                       "the walk must set \(flipped.identifier) back to \(value) before the app goes away; on screen: \(onScreen(app))")
    }

    /// A person flips a switch by its knob. A SwiftUI toggle row's switch
    /// element spans the row, and its centre is the label, which flips
    /// nothing on iOS; so a switch is tapped at its knob.
    @MainActor
    private func tapLikeAPerson(_ target: XCUIElement, type: XCUIElement.ElementType) {
        guard type == .switch else { return target.tap() }
        let knob = target.switches.firstMatch
        if knob.exists, knob.isHittable {
            knob.tap()
        } else {
            target.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        }
    }

    /// At rest the floating tab bar's glass lies over the list's last visible row; a person
    /// scrolls that row up before tapping it (the list's bottom inset lets every row clear the
    /// bar). The walk does the same, so a tap meant for a row's switch never lands on the bar.
    @MainActor
    private func scrollClearOfTabBar(_ target: XCUIElement, in app: XCUIApplication) {
        let bar = app.tabBars.firstMatch
        let window = surface(app)
        // A bottom bar only: iPad's tab bar sits at the top.
        if bar.exists, bar.frame.minY > window.frame.midY {
            for _ in 0..<3 {
                let overlap = target.frame.maxY - bar.frame.minY
                guard overlap > -8 else { break }
                let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -(overlap + 48))))
                RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            }
        }
        scrollClearOfNavigationBar(target, in: app)
    }

    /// The same at the top: the walk's "settings-bottom" screen is Settings scrolled to its end,
    /// where the Developer section's top rows rest under the glass navigation bar. XCUITest still
    /// calls such a row hittable, so its tap landed on the bar and the row read as dead
    /// (settings.developer.switches in run 47510666020, settings.developer.performance in run
    /// 47678297730; carried from #75145). A person scrolls the row down into view first; so
    /// does the walk.
    @MainActor
    private func scrollClearOfNavigationBar(_ target: XCUIElement, in app: XCUIApplication) {
        let bar = app.navigationBars.firstMatch
        let window = surface(app)
        guard bar.exists, bar.frame.maxY < window.frame.midY else { return }
        for _ in 0..<3 {
            let overlap = bar.frame.maxY - target.frame.minY
            guard overlap > -8 else { return }
            let start = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: overlap + 48)))
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }
    }

    private struct ControlKey: Hashable {
        let key: String
        let identifier: String
        let label: String
        let type: XCUIElement.ElementType
    }

    @MainActor
    private func controlKeys(in app: XCUIApplication) -> [ControlKey] {
        var seen = Set<String>()
        var out: [ControlKey] = []
        for type in [XCUIElement.ElementType.button, .link, .switch, .segmentedControl, .cell] {
            let query = app.descendants(matching: type)
            for index in 0..<min(query.count, 60) {
                let el = query.element(boundBy: index)
                guard el.exists, el.isHittable else { continue }
                let identifier = el.identifier
                let label = el.label
                let key = identifier.isEmpty ? "\(type.rawValue):\(label)" : identifier
                guard !key.isEmpty, !label.isEmpty || !identifier.isEmpty, seen.insert(key).inserted else { continue }
                out.append(ControlKey(key: key, identifier: identifier, label: label, type: type))
            }
        }
        return out
    }

    @MainActor
    private func resolve(_ control: ControlKey, in app: XCUIApplication) -> XCUIElement {
        let query = app.descendants(matching: control.type)
        if !control.identifier.isEmpty {
            return query[control.identifier].firstMatch
        }
        return query.matching(NSPredicate(format: "label == %@", control.label)).firstMatch
    }

    /// What a person would see change: the element tree minus frames and
    /// addresses, the app's state (a link opens Safari), and springboard alerts.
    @MainActor
    private func signature(_ app: XCUIApplication) -> String {
        guard app.state == .runningForeground else { return "state:\(app.state.rawValue)" }
        var tree = app.debugDescription
        tree = tree.replacingOccurrences(of: #"0x[0-9a-fA-F]+"#, with: "", options: .regularExpression)
        tree = tree.replacingOccurrences(of: #"\{\{[^}]*\}, \{[^}]*\}\}"#, with: "", options: .regularExpression)
        let alerts = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.count
        return "\(tree)|alerts:\(alerts)"
    }

    /// The screen a control's tap starts from: its whole element tree with
    /// frames (so the scroll position counts too), springboard alerts, and
    /// the selected tab.
    private struct StartPoint {
        let layout: String
        let tab: String?
    }

    @MainActor
    private func layout(_ app: XCUIApplication) -> String {
        guard app.state == .runningForeground else { return "state:\(app.state.rawValue)" }
        let tree = app.debugDescription.replacingOccurrences(of: #"0x[0-9a-fA-F]+"#, with: "", options: .regularExpression)
        let alerts = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.count
        return "\(tree)|alerts:\(alerts)"
    }

    /// The layout once two readings in a row agree (a launch may still be
    /// animating), for up to 2 seconds.
    @MainActor
    private func startPoint(_ app: XCUIApplication) -> StartPoint {
        var last = layout(app)
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
            let now = layout(app)
            if now == last { break }
            last = now
        }
        let selected = app.tabBars.buttons.matching(NSPredicate(format: "isSelected == true")).firstMatch
        return StartPoint(layout: last, tab: selected.exists ? selected.label : nil)
    }

    @MainActor
    private func waitForLayout(_ wanted: String, in app: XCUIApplication, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if layout(app) == wanted { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        } while Date() < deadline
        return false
    }

    /// Back to `start` in the running app, the way a person would: the tab
    /// the walk started on, the navigation bar's back button, an alert's or
    /// a sheet's Cancel, Close or Done, then a switch tapped back. After each
    /// it compares the whole tree with `start`; a control in `skip` is never
    /// tapped. A link that opened Safari is undone by closing Safari and
    /// bringing the app back. nil when only a relaunch helps (the app quit
    /// or would not come back) or nothing here leads anywhere; false when
    /// the ways back were tried and the screen still differs.
    @MainActor
    private func returnToStart(
        _ start: StartPoint, in app: XCUIApplication, skip: Set<String>, flipBack: XCUIElement?
    ) -> Bool? {
        if app.state != .runningForeground {
            // A link handed off to Safari: close it (as launch() does before
            // every launch, so Safari never stays in front on iPad) and bring
            // the app back, then compare as for any other way back.
            let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
            if safari.state != .notRunning { safari.terminate() }
            guard app.state != .notRunning else { return nil }
            app.activate()
            guard app.wait(for: .runningForeground, timeout: 5) else { return nil }
        }
        if waitForLayout(start.layout, in: app, timeout: 1) { return holds(start.layout, in: app) }
        var tried = false
        for round in 0..<3 {
            var ways: [XCUIElement] = []
            // The switch the tap flipped, flipped back first (first round
            // only, or it would flip again): a back or Done button the start
            // screen itself shows would otherwise leave it.
            if round == 0, let flipBack { ways.append(flipBack) }
            if let tab = start.tab {
                let button = app.tabBars.buttons[tab]
                if button.exists, !button.isSelected { ways.append(button) }
            }
            ways.append(app.navigationBars.buttons["BackButton"])
            for label in ["Cancel", "Close", "Not Now", "Done"] {
                ways.append(app.alerts.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch)
                ways.append(app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch)
            }
            var acted = false
            for way in ways where way.exists && way.isHittable {
                guard !skip.contains(way.identifier), !skip.contains(way.label) else { continue }
                way.tap()
                acted = true
                tried = true
                if waitForLayout(start.layout, in: app, timeout: 2) { return holds(start.layout, in: app) }
                break
            }
            if !acted { break }
        }
        return tried ? false : nil
    }

    /// The screen stays exactly `wanted` for as long as a tap's judgement
    /// waits (3 s, `waitForChange`). A relaunch cancelled anything the last
    /// control left pending; going back does not, so a late sheet or fetch
    /// from it could land in the next control's window and make a dead
    /// control look alive. Any change in that time means a relaunch instead.
    @MainActor
    private func holds(_ wanted: String, in app: XCUIApplication) -> Bool {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if layout(app) != wanted { return false }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        return layout(app) == wanted
    }

    @MainActor
    private func waitForChange(from before: String, in app: XCUIApplication, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if signature(app) != before { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        } while Date() < deadline
        return false
    }

    // MARK: - Helpers

    /// The mock account (DEBUG builds only), signed in past setup or signed
    /// out on sign-in, in English, never restoring the last tab.
    @MainActor
    private func launch(
        app: XCUIApplication = XCUIApplication(),
        signedIn: Bool = true,
        setupComplete: Bool = true,
        arguments: [String] = [],
        environment: [String: String] = [:]
    ) -> XCUIApplication {
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-tabbar-probe", "-cmux-mobile-no-restore"]
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        if signedIn {
            app.launchArguments += ["-cmuxMobile.setupComplete", setupComplete ? "YES" : "NO"]
        } else {
            app.launchEnvironment["CMUX_MOBILE_CLEAR_AUTH"] = "1"
        }
        app.launchArguments += arguments
        for (key, value) in environment {
            app.launchEnvironment[key] = value
        }
        // A link the walk tapped hands off to Safari. On iPad Safari then
        // stays in front of the relaunched app, so the next steps
        // judge Safari's page, and every runner kill on iPad (runs
        // 43002601165 and 43050303670, "Test crashed with signal kill")
        // came at the first launch after such a handoff. Each launch starts
        // with Safari closed.
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        if safari.state != .notRunning { safari.terminate() }
        app.launch()
        if signedIn && setupComplete {
            // The first mock run may still ask for a team.
            let choose = app.scrollViews["setup.teams.choose"]
            if choose.waitForExistence(timeout: 3), app.buttons["Manaflow"].exists { app.buttons["Manaflow"].tap() }
        }
        capture("launch-\(signedIn ? "signed-in" : "signed-out")", app)
        return app
    }

    /// Signed in: the shell's tab bar, or a first run's setup: its intro strip (the page sign-in
    /// opens on since the first-run onboarding came back, #73735) or its team picker. The iPad
    /// leg's first run lands on the intro, so all four providers read as "not signed in" there
    /// though each signed in (run 47678297730: on screen setup.intro.skip after every provider).
    @MainActor
    private func waitForSignedIn(_ app: XCUIApplication, timeout: TimeInterval) -> Bool {
        waitForAny([app.shellMarker, app.scrollViews["setup.teams.choose"],
                    app.buttons["setup.intro.continue"], app.buttons["setup.intro.skip"]], timeout: timeout)
    }

    /// What the reviewer would see, short enough for a failure message: the
    /// app state, any system alert, and the first labelled elements.
    @MainActor
    private func onScreen(_ app: XCUIApplication) -> String {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let alerts = springboard.alerts.allElementsBoundByIndex.map(\.label)
        let lines = app.debugDescription
            .split(separator: "\n")
            .compactMap { line -> String? in
                guard let range = line.range(of: "identifier: '") ?? line.range(of: "label: '") else { return nil }
                return String(line[range.lowerBound...].prefix(60))
            }
        return "state \(app.state.rawValue), alerts \(alerts), elements \(lines.prefix(14).joined(separator: " | "))"
    }

    /// The transcript's message rows on screen, top to bottom: id and the
    /// start of the spoken label.
    @MainActor
    private func transcript(_ messages: XCUIElementQuery) -> String {
        messages.allElementsBoundByIndex
            .filter(\.exists)
            .sorted { $0.frame.minY < $1.frame.minY }
            .map { "\($0.identifier.replacingOccurrences(of: "conversation.message.", with: "")): \($0.label.prefix(40))" }
            .joined(separator: " | ")
    }

    @MainActor
    private func element(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)[identifier].firstMatch
    }

    @MainActor
    private func tapWhenReady(_ element: XCUIElement, in app: XCUIApplication) {
        XCTAssertTrue(element.waitForExistence(timeout: 8), "missing \(element.description)")
        if element.isHittable {
            element.tap()
        } else {
            element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
    }

    @MainActor
    private func waitForAny(_ elements: [XCUIElement], timeout: TimeInterval) -> Bool {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in elements.contains { $0.exists } },
            object: nil
        )
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    /// Something the walk could not judge. The report lists every note as a
    /// warning (it reads the `GATE-NOTE` lines from the suite log), so a gap
    /// never reads as a pass.
    @MainActor
    private func gateNote(_ name: String, _ message: String) {
        let note = XCTAttachment(string: "\(name): \(message)")
        note.name = "gate-note-\(name)"
        note.lifetime = .keepAlways
        add(note)
        print("GATE-NOTE \(name): \(message)")
    }

    /// What gestures and coordinate taps go to: the app's window, not the
    /// app element. The window's frame is in screen points like every other
    /// element's, which keeps coordinate gestures correct in native iPad
    /// windows and in iPhone Duo's split display.
    @MainActor
    private func surface(_ app: XCUIApplication) -> XCUIElement {
        let window = app.windows.firstMatch
        return window.exists ? window : app
    }

    /// The iPad simulator. The environment is more reliable than the app's
    /// idiom when this suite is running through a device-family matrix.
    private var isIPad: Bool {
        let environment = ProcessInfo.processInfo.environment
        return (environment["SIMULATOR_MODEL_IDENTIFIER"] ?? "").hasPrefix("iPad")
            || (environment["SIMULATOR_DEVICE_NAME"] ?? "").hasPrefix("iPad")
    }

    /// Scrolls until the element is on screen or the content stops moving
    /// (its end). The number of rows per swipe depends on window size and Dynamic Type.
    @MainActor
    private func scrollTo(_ element: XCUIElement, in app: XCUIApplication) {
        var last = ""
        for _ in 0..<40 where !(element.exists && element.isHittable) {
            surface(app).swipeUp(velocity: .slow)
            let now = app.debugDescription.replacingOccurrences(of: #"0x[0-9a-fA-F]+"#, with: "", options: .regularExpression)
            if now == last { break }
            last = now
        }
    }

    @MainActor
    private func assertNothingOffscreen(_ app: XCUIApplication, step: String) {
        let appWindow = app.windows.firstMatch
        let window = appWindow.frame
        guard !window.isEmpty else { return }
        // The system keyboard (its keys, shortcut bar and predictions) is not
        // the app's: iOS draws it in its own window, across the whole screen.
        // Only controls in the app's own window are judged, and any that sit
        // inside a keyboard's frame are the keyboard's.
        let keyboards = app.keyboards.allElementsBoundByIndex.map(\.frame).filter { !$0.isEmpty }
        let buttons = appWindow.buttons
        for index in 0..<min(buttons.count, 40) {
            let button = buttons.element(boundBy: index)
            guard button.exists, button.isHittable else { continue }
            let frame = button.frame
            if keyboards.contains(where: { $0.contains(CGPoint(x: frame.midX, y: frame.midY)) }) { continue }
            // A row the list has scrolled past the top edge is half gone like one past the
            // bottom. Rows wholly on screen are judged, and the screen is also judged before
            // any scroll, where nothing is cut at the top.
            if frame.minY < window.minY - 1 { continue }
            // A row of a scrolling list may run past the bottom edge; a
            // control cut off at the sides is a layout glitch.
            XCTAssertTrue(
                frame.minX >= window.minX - 1 && frame.maxX <= window.maxX + 1 && frame.intersects(window),
                "\(step): \(button.identifier.isEmpty ? button.label : button.identifier) is outside the window \(frame) vs \(window)"
            )
        }
    }

    @MainActor
    private func capture(_ name: String, _ app: XCUIApplication) {
        // Include system overlays and the window edges in the evidence.
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "gate-\(isIPad ? "ipad" : "iphone")-\(name)"
        shot.lifetime = .keepAlways
        add(shot)
    }
}
