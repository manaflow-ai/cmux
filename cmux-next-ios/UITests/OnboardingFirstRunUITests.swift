import XCTest

/// The first-run onboarding, end to end on mock data: Welcome, email sign-in,
/// the intro's strip of real cmux screens, the space choice, Connect your Mac
/// (which waits until a Mac allows this iPhone) and notifications, then Chief.
///
/// `testFlow*` check behavior. `testCapture*` attach every page in light and
/// dark, at the default text size and at accessibility sizes, with its error,
/// waiting, asking, refused, ready and back states (`uistate~~…` attachments,
/// `UIStateCapture.swift`).
final class OnboardingFirstRunUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase
    private static let signedOut = ["CMUX_MOBILE_MOCK_AUTH": "1", "CMUX_MOBILE_CLEAR_AUTH": "1"]
    private static let mock = ["CMUX_MOBILE_MOCK_AUTH": "1"]
    /// A fresh first run: setup not done, nothing restored.
    private static let firstRun = ["-cmux-mobile-no-restore", "-cmuxMobile.setupComplete", "NO"]
    private static let axText = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"]
    private static let largeText = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryXXXL"]
    /// The plans page exists only with billing on (BillingGate: off as v1 ships; the DEBUG switch turns it on).
    private static let billingOn = ["-devswitch.billing.enabled", "on"]

    private static func at(_ step: String, _ extra: [String] = []) -> [String] {
        firstRun + ["-cmux-mobile-setup-step", step] + extra
    }

    private static func approval(_ states: String) -> [String] { ["-cmux-mobile-setup-approval", states] }

    // MARK: - Behavior

    @MainActor
    private func launch(_ args: [String], env: [String: String] = mock) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments += args
        for (key, value) in env { app.launchEnvironment[key] = value }
        app.launch()
        return app
    }

    /// A first run opens on the intro and ends on Chief's conversation (the Chief tab's root)
    /// after the last question: no "Start your first agent" page (Aziz 2026-11-28: it was redundant).
    @MainActor
    func testFlowSetupEndsOnChief() {
        let app = launch(Self.firstRun)
        defer { app.terminate() }
        var seen: [String] = []
        let tabBar = app.shellMarker
        for _ in 0..<10 where !tabBar.exists {
            // The tapped page's controls stay in the tree while it slides out: wait for them to
            // leave before looking again, so a second tap never lands mid-push.
            if app.buttons["setup.intro.continue"].exists {
                seen.append("intro")
                app.leaveIntro()
                _ = app.buttons["setup.intro.continue"].waitForNonExistence(timeout: 5)
            } else if app.scrollViews["setup.teams.choose"].exists, app.buttons["Manaflow"].exists {
                seen.append("team")
                app.buttons["Manaflow"].tap()
                _ = app.scrollViews["setup.teams.choose"].waitForNonExistence(timeout: 5)
            } else if app.buttons["setup.pair-mac.cta"].exists {
                seen.append("pair-mac")
                app.buttons["setup.pair-mac.cta"].tap()
                _ = app.buttons["setup.pair-mac.cta"].waitForNonExistence(timeout: 5)
            } else if app.buttons["Not now"].exists {
                seen.append("not-now")
                app.buttons["Not now"].tap()
                _ = app.buttons["Not now"].waitForNonExistence(timeout: 5)
            } else {
                _ = waitForAny(app, ["setup.intro.continue", "setup.pair-mac.cta", "Not now", "Manaflow"])
            }
        }
        XCTAssertEqual(seen.first, "intro", "setup must open with the intro (pages: \(seen))")
        XCTAssertTrue(tabBar.waitForExistence(timeout: 15), "setup must end on Chief (pages: \(seen))\n\(app.debugDescription)")
        XCTAssertTrue(app.shellTab("Chief").isSelected, "setup ends on the Chief tab\n\(app.debugDescription)")
        XCTAssertTrue(app.textViews["conversation.composer.text"].waitForExistence(timeout: 15),
                      "the first launch lands in the main Chief's conversation\n\(app.debugDescription)")
        XCTAssertFalse(C.label(app, contains: "Start your first agent").exists, "the first agent page is gone")
        attachShot(group: "flow", id: "chief-after-setup", look: .dark, miss: nil)
    }

    /// The intro is a strip of pages: a swipe moves to the next screenshot, Continue moves to the
    /// next page, and a dot moves to its page. Continue leaves from the last page, where Skip hides.
    @MainActor
    func testFlowIntroStripPages() {
        let app = launch(Self.firstRun)
        defer { app.terminate() }
        let tour = app.scrollViews["setup.intro.tour"].firstMatch
        XCTAssertTrue(tour.waitForExistence(timeout: 20), "intro strip\n\(app.debugDescription)")
        let first = app.buttons["setup.intro.dot.terminal"]
        XCTAssertTrue(first.isSelected, "the strip opens on its first page")
        XCTAssertTrue(app.buttons["setup.intro.skip"].waitForExistence(timeout: 5), "Skip shows on the first page")
        let firstFrame = tour.frame
        tour.swipeLeft()
        let agent = app.buttons["setup.intro.dot.agent"]
        XCTAssertTrue(waitForSelected(agent), "a swipe moves to the second page")
        XCTAssertNil(stripShows(app, page: "agent"))
        attachShot(group: "flow", id: "intro-after-swipe", look: .dark, miss: nil)
        let continueButton = app.buttons["setup.intro.continue"]
        continueButton.tap()
        XCTAssertTrue(waitForSelected(app.buttons["setup.intro.dot.chief"]), "Continue moves to the next page")
        XCTAssertNil(stripShows(app, page: "chief"))
        XCTAssertFalse(app.scrollViews["setup.teams.choose"].exists, "Continue stays on the strip before its last page")
        attachShot(group: "flow", id: "intro-after-continue", look: .dark, miss: nil)
        app.buttons["setup.intro.dot.browser"].tap()
        XCTAssertTrue(waitForSelected(app.buttons["setup.intro.dot.browser"]), "a dot moves to its page")
        XCTAssertNil(stripShows(app, page: "browser"))
        // Skip stays in the bar on the last page, hidden and disabled, so the bar keeps its height.
        XCTAssertTrue(waitForDisabled(app.buttons["setup.intro.skip"]), "Skip hides on the last page")
        // Skip leaving the bar moves nothing: the strip keeps its top and height (it jumped up and
        // grew when the empty bar collapsed, Aziz 2026-12-02).
        if let moved = frameMoves(tour, from: firstFrame, within: 1.5) {
            XCTFail("the strip moved when Skip left: \(firstFrame) on the first page, \(moved) on the last")
        }
        attachShot(group: "flow", id: "intro-last-page", look: .dark, miss: nil)
        continueButton.tap()
        XCTAssertTrue(app.scrollViews["setup.teams.choose"].waitForExistence(timeout: 10),
                      "Continue on the last page leaves the strip for the next step\n\(app.debugDescription)")
    }

    /// Each dot moves the strip to its page's screenshot, not only its line and dot, jumping
    /// forward (to the last page) and back, in light and dark. Round 7's captures, which opened
    /// the strip at a page before it was laid out, named one page over another's screenshot.
    @MainActor
    func testFlowIntroDotsShowTheirPage() {
        // Leave the simulator's look as it was: the flow tests after this one label shots by it.
        let before = XCUIDevice.shared.appearance
        defer { XCUIDevice.shared.appearance = before }
        for look in Look.allCases {
            XCUIDevice.shared.appearance = look.device
            let app = launch(Self.firstRun + ["-cmuxMobile.settings.appearance", look.rawValue])
            XCTAssertTrue(app.buttons["setup.intro.dot.terminal"].waitForExistence(timeout: 20), "intro, \(look)\n\(app.debugDescription)")
            for page in ["browser", "agent", "chief", "terminal"] {
                if let miss = openIntroPage(app, page) {
                    attachShot(group: "flow", id: "intro-dot-\(page)", look: look, miss: miss)
                    XCTFail("\(miss), \(look)")
                }
            }
            app.terminate()
        }
    }

    /// Skip leaves the strip from its first page for the next planned step (Aziz 2026-12-01).
    @MainActor
    func testFlowIntroSkip() {
        let app = launch(Self.firstRun)
        defer { app.terminate() }
        let skip = app.buttons["setup.intro.skip"]
        XCTAssertTrue(skip.waitForExistence(timeout: 20), "Skip on the intro\n\(app.debugDescription)")
        XCTAssertTrue(app.buttons["setup.intro.dot.terminal"].isSelected,
                      "Skip from the first page")
        skip.tap()
        XCTAssertTrue(app.scrollViews["setup.teams.choose"].waitForExistence(timeout: 10),
                      "Skip opens the next planned step\n\(app.debugDescription)")
        // The intro's controls stay in the tree while it slides out.
        XCTAssertTrue(app.buttons["setup.intro.continue"].waitForNonExistence(timeout: 5), "the strip left")
        if UIDevice.current.userInterfaceIdiom == .pad {
            let row = app.buttons["setup.teams.personal"].firstMatch
            XCTAssertTrue(row.wait(for: \.isHittable, toEqual: true, timeout: 5))
            XCTAssertEqual(row.frame.midX, app.windows.firstMatch.frame.midX, accuracy: 2)
            XCTAssertLessThanOrEqual(row.frame.width, 480)
        }
        attachShot(group: "flow", id: "intro-after-skip", look: .dark, miss: nil)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.buttons["setup.intro.continue"].waitForExistence(timeout: 10), "Back returns to the strip")
    }

    /// Setup's footer Sign out is a 44 pt target on the root and on a pushed page: it was the bare
    /// text, 52 × 16 pt, on every setup page.
    @MainActor
    func testFlowSetupSignOutIsAFullSizeTarget() {
        for args in [Self.firstRun, Self.at("pairMac")] {
            let app = launch(args)
            defer { app.terminate() }
            let signOut = app.buttons["setup.sign-out"].firstMatch
            XCTAssertTrue(signOut.wait(for: \.isHittable, toEqual: true, timeout: 20),
                          "Sign out on setup (\(args))\n\(app.debugDescription)")
            XCTAssertGreaterThanOrEqual(signOut.frame.height, 44, "Sign out's height (\(args)): \(signOut.frame)")
            XCTAssertGreaterThanOrEqual(signOut.frame.width, 44, "Sign out's width (\(args)): \(signOut.frame)")
        }
    }

    /// A team and its Mac count used to overflow the fixed 60-point row.
    @MainActor
    func testFlowIPadSpaceRowsGrowWithAccessibilityText() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "Requires iPad setup")
        let app = launch(Self.at("team", Self.axText))
        defer { app.terminate() }
        let team = app.buttons["Manaflow"].firstMatch
        let fleet = app.buttons["Build Fleet"].firstMatch
        let create = app.buttons["setup.teams.create"].firstMatch
        for row in [team, fleet, create] {
            XCTAssertTrue(row.wait(for: \.isHittable, toEqual: true, timeout: 10))
        }
        XCTAssertGreaterThan(fleet.frame.height, 60)
        XCTAssertLessThanOrEqual(team.frame.maxY, fleet.frame.minY)
        XCTAssertLessThanOrEqual(fleet.frame.maxY, create.frame.minY)
        let look: Look = XCUIDevice.shared.appearance == .dark ? .dark : .light
        attachShot(group: "flow", id: "team-ax-text", look: look, miss: nil)
    }

    /// Connect your Mac offers Continue only once a Mac in the space allows this iPhone; while the
    /// Mac asks, the page says so and the button is Not now.
    @MainActor
    func testFlowConnectYourMacWaitsForTheMacToAllowThePhone() {
        let asking = launch(Self.at("pairMac", Self.approval("asking")))
        let cta = asking.buttons["setup.pair-mac.cta"]
        XCTAssertTrue(cta.waitForExistence(timeout: 20), "Connect your Mac\n\(asking.debugDescription)")
        XCTAssertTrue(C.label(asking, contains: "Allow this \(asking.expectedDeviceName) on").waitForExistence(timeout: 5), "the page says the Mac is asking")
        XCTAssertEqual(cta.label, "Not now", "no Continue while the Mac asks")
        asking.terminate()

        let allowed = launch(Self.at("pairMac", Self.approval("allowed")))
        defer { allowed.terminate() }
        let ready = allowed.buttons["setup.pair-mac.cta"]
        XCTAssertTrue(ready.waitForExistence(timeout: 20))
        XCTAssertTrue(C.label(allowed, contains: "is ready").waitForExistence(timeout: 5), "the page says the Mac is ready")
        XCTAssertEqual(ready.label, "Continue")
    }

    /// A Mac the phone can't reach, or whose pairing failed, says so (not "Connecting…" forever,
    /// and not "didn't allow" for a failure); Try Again shows only where it can help, and the
    /// button stays Not now.
    @MainActor
    func testFlowConnectYourMacSaysWhenItCantReachTheMac() {
        let unreachable = launch(Self.at("pairMac", Self.approval("unreachable")))
        let cta = unreachable.buttons["setup.pair-mac.cta"]
        XCTAssertTrue(cta.waitForExistence(timeout: 20), "Connect your Mac\n\(unreachable.debugDescription)")
        XCTAssertTrue(C.label(unreachable, contains: "Can't reach").waitForExistence(timeout: 5), "the page says the Mac can't be reached")
        XCTAssertTrue(unreachable.buttons["connect-mac.try-again"].exists, "Try Again on the row\n\(unreachable.debugDescription)")
        XCTAssertFalse(unreachable.buttons["connect-mac.ask-again"].exists, "Ask Again is for a refusal only")
        XCTAssertEqual(cta.label, "Not now")
        unreachable.terminate()

        let failed = launch(Self.at("pairMac", Self.approval("failed")))
        XCTAssertTrue(failed.buttons["setup.pair-mac.cta"].waitForExistence(timeout: 20))
        XCTAssertTrue(C.label(failed, contains: "Couldn't connect to").waitForExistence(timeout: 5), "a failure is not a refusal")
        XCTAssertTrue(C.label(failed, contains: "identity changed").exists, "the failure's reason shows\n\(failed.debugDescription)")
        XCTAssertTrue(C.label(failed, contains: "this \(failed.expectedDeviceName) won't connect").exists)
        XCTAssertFalse(C.label(failed, contains: "didn't allow").exists)
        // A changed Mac key fails again on any link: no Try Again, only the Settings way out.
        XCTAssertFalse(failed.buttons["connect-mac.try-again"].exists, "no Try Again for a changed Mac key")
        failed.terminate()

        let retry = launch(Self.at("pairMac", Self.approval("failed-retry")))
        XCTAssertTrue(retry.buttons["setup.pair-mac.cta"].waitForExistence(timeout: 20))
        XCTAssertTrue(C.label(retry, contains: "Nobody answered").waitForExistence(timeout: 5), "the failure as a sentence")
        XCTAssertTrue(retry.buttons["connect-mac.try-again"].exists, "Try Again where asking again can help")
        retry.terminate()

        let signedOut = launch(Self.at("pairMac", Self.approval("signed-out")))
        defer { signedOut.terminate() }
        XCTAssertTrue(signedOut.buttons["setup.pair-mac.cta"].waitForExistence(timeout: 20))
        XCTAssertTrue(C.label(signedOut, contains: "Sign in again").waitForExistence(timeout: 5), "a session that ended says so")
        XCTAssertFalse(signedOut.buttons["connect-mac.try-again"].exists, "Try Again can't sign in")
    }

    /// The Mac appears, asks, then allows the phone (the pair demo): the page follows each answer.
    @MainActor
    func testFlowConnectYourMacFollowsTheMacsAnswer() {
        let app = launch(["-cmux-mobile-setup-pair"] + Self.firstRun)
        defer { app.terminate() }
        let cta = app.buttons["setup.pair-mac.cta"]
        XCTAssertTrue(cta.waitForExistence(timeout: 20), "Connect your Mac\n\(app.debugDescription)")
        XCTAssertTrue(C.label(app, contains: "Waiting for your Mac").waitForExistence(timeout: 5), "no Mac yet")
        XCTAssertTrue(C.label(app, contains: "Allow this \(app.expectedDeviceName) on").waitForExistence(timeout: 10), "the Mac asks")
        XCTAssertEqual(cta.label, "Not now")
        XCTAssertTrue(C.label(app, contains: "is ready").waitForExistence(timeout: 10), "the Mac allowed the phone")
        XCTAssertEqual(cta.label, "Continue")
    }

    /// Back from the last page returns to the page before it.
    @MainActor
    func testFlowBackReturnsToThePreviousPage() {
        let app = launch(Self.at("notifications"))
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["Turn on notifications"].waitForExistence(timeout: 20), "notifications page\n\(app.debugDescription)")
        let back = app.navigationBars.buttons.firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5), "Back on the notifications page\n\(app.debugDescription)")
        back.tap()
        XCTAssertTrue(app.buttons["setup.pair-mac.cta"].waitForExistence(timeout: 10),
                      "Back must return to Connect your Mac\n\(app.debugDescription)")
    }

    /// Gone, or still in the tree but disabled (a hidden toolbar item keeps its place).
    @MainActor
    private func waitForDisabled(_ element: XCUIElement, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if !element.exists || !element.isEnabled { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline
        return !element.exists || !element.isEnabled
    }

    /// The element (an intro dot) is the selected one within `timeout`.
    @MainActor
    private func waitForSelected(_ element: XCUIElement, timeout: TimeInterval = 6) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if element.isSelected { return true }
            Self.pause(0.25)
        }
        return false
    }

    /// Nil once the strip shows `page`, reached the way a person does: a tap on its dot.
    @MainActor
    private func openIntroPage(_ app: XCUIApplication, _ page: String) -> String? {
        let dot = app.buttons["setup.intro.dot.\(page)"]
        guard dot.waitForExistence(timeout: 20) else { return "no \(page) dot" }
        dot.tap()
        guard waitForSelected(dot) else { return "the \(page) dot did not become the current one" }
        return stripShows(app, page: page)
    }

    /// Nil once `page`'s screenshot sits in the middle of the strip, else why not: the line and
    /// the dots follow the strip's page, so they alone can name a page the strip is not showing.
    @MainActor
    private func stripShows(_ app: XCUIApplication, page: String, timeout: TimeInterval = 6) -> String? {
        let shot = app.descendants(matching: .any)["setup.intro.page.\(page)"].firstMatch
        let middle = app.windows.firstMatch.frame.midX
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if shot.exists, abs(shot.frame.midX - middle) < 8 { return nil }
            Self.pause(0.25)
        }
        let at = shot.exists ? "its middle is at x \(Int(shot.frame.midX)), not \(Int(middle))" : "it is not on screen"
        return "the strip does not show the \(page) page: \(at)"
    }

    /// The first frame `element` takes in the next `seconds` whose top or height is more than
    /// half a point off `expected`, or nil if it holds still that long.
    @MainActor
    private func frameMoves(_ element: XCUIElement, from expected: CGRect, within seconds: TimeInterval) -> CGRect? {
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            let now = element.frame
            if abs(now.minY - expected.minY) > 0.5 || abs(now.height - expected.height) > 0.5 { return now }
            Self.pause(0.1)
        } while Date() < deadline
        return nil
    }

    @MainActor
    private func waitForAny(_ app: XCUIApplication, _ ids: [String], timeout: TimeInterval = 8) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if ids.contains(where: { app.buttons[$0].exists }) { return true }
            Self.pause(0.3)
        }
        return false
    }

    // MARK: - Every page, every state

    @MainActor
    func testCaptureSignIn() {
        let g = "A Welcome and sign-in"
        capture([
            Scene(group: g, id: "welcome", env: Self.signedOut, signedIn: false, settle: 6),
            Scene(group: g, id: "welcome-intro-midway", args: ["-cmux-mobile-intro-freeze", "1.4"], env: Self.signedOut, signedIn: false, settle: 3),
            Scene(group: g, id: "welcome-error", args: ["-cmux-mobile-welcome-error"], env: Self.signedOut, signedIn: false, settle: 6),
            Scene(group: g, id: "welcome-large-text", args: Self.largeText, env: Self.signedOut, signedIn: false, settle: 6),
            Scene(group: g, id: "welcome-ax-text", args: Self.axText, env: Self.signedOut, signedIn: false, settle: 6),
            Scene(group: g, id: "email", env: Self.signedOut, signedIn: false, settle: 5) { app in
                C.tap(C.label(app, contains: "Continue with email"), "Continue with email")
            },
            Scene(group: g, id: "email-code", args: ["-cmux-mobile-email", "someone@example.com", "-cmux-mobile-no-restore"],
                  env: Self.signedOut, signedIn: false, settle: 4) { app in
                C.wait(app.textFields["Code"].firstMatch, "code field")
            },
            Scene(group: g, id: "email-code-wrong", args: ["-cmux-mobile-email", "someone@example.com", "-cmux-mobile-no-restore"],
                  env: Self.signedOut, signedIn: false, settle: 4) { app in
                C.steps([
                    { C.showKeyboard(app, field: app.textFields["Code"].firstMatch, "code field") },
                    { app.typeText("111111"); return nil },
                ])
            },
        ])
    }

    @MainActor
    func testCaptureSetup() {
        let g = "B Setup"
        capture([
            Scene(group: g, id: "intro", args: Self.firstRun, env: Self.mock, signedIn: false, settle: 3) { app in
                C.wait(app.buttons["setup.intro.continue"], "intro")
            },
            // Each page through its dot, as a person reaches it; a miss if the strip doesn't show it.
            Scene(group: g, id: "intro-page-agent", args: Self.firstRun, env: Self.mock,
                  signedIn: false, settle: 3) { app in self.openIntroPage(app, "agent") },
            Scene(group: g, id: "intro-page-chief", args: Self.firstRun, env: Self.mock,
                  signedIn: false, settle: 3) { app in self.openIntroPage(app, "chief") },
            Scene(group: g, id: "intro-page-browser", args: Self.firstRun, env: Self.mock,
                  signedIn: false, settle: 3) { app in self.openIntroPage(app, "browser") },
            Scene(group: g, id: "intro-after-swipe", args: Self.firstRun, env: Self.mock, signedIn: false, settle: 3) { app in
                C.steps([
                    { C.wait(app.scrollViews["setup.intro.tour"].firstMatch, "intro strip") },
                    { app.scrollViews["setup.intro.tour"].firstMatch.swipeLeft(); return nil },
                ])
            },
            Scene(group: g, id: "intro-large-text", args: Self.firstRun + Self.largeText, env: Self.mock, signedIn: false, settle: 3) { app in
                C.wait(app.buttons["setup.intro.continue"], "intro")
            },
            Scene(group: g, id: "intro-ax-text", args: Self.firstRun + Self.axText, env: Self.mock, signedIn: false, settle: 3) { app in
                C.wait(app.buttons["setup.intro.continue"], "intro")
            },
            Scene(group: g, id: "intro-after-continue", args: Self.firstRun, env: Self.mock, signedIn: false, settle: 3) { app in
                C.steps([
                    { C.tap(app.buttons["setup.intro.continue"], "intro Continue") },
                    { self.waitForSelected(app.buttons["setup.intro.dot.agent"]) ? nil : "Continue did not move to the second page" },
                ])
            },
            Scene(group: g, id: "team-after-skip", args: Self.firstRun, env: Self.mock, signedIn: false, settle: 3) { app in
                C.steps([
                    { C.tap(app.buttons["setup.intro.skip"], "intro Skip") },
                    { C.wait(app.scrollViews["setup.teams.choose"], "team chooser") },
                ])
            },
            Scene(group: g, id: "team-after-last-continue", args: Self.firstRun, env: Self.mock,
                  signedIn: false, settle: 3) { app in
                C.steps([
                    { self.openIntroPage(app, "browser") },
                    { C.tap(app.buttons["setup.intro.continue"], "intro Continue on the last page") },
                    { C.wait(app.scrollViews["setup.teams.choose"], "team chooser") },
                ])
            },
            Scene(group: g, id: "notifications", args: Self.at("notifications"), env: Self.mock, signedIn: false, settle: 3),
            // The finale between setup's last page and Home.
            Scene(group: g, id: "finale", args: Self.at("notifications"), env: Self.mock, signedIn: false, settle: 3) { app in
                C.steps([
                    { C.tap(app.buttons["setup.notifications.not-now"], "Not now") },
                    { C.wait(C.any(app, "setup.finale"), "finale") },
                ])
            },
            Scene(group: g, id: "after-not-now-home", args: Self.at("notifications"), env: Self.mock, signedIn: false, settle: 3) { app in
                C.steps([
                    { C.tap(app.buttons["setup.notifications.not-now"], "Not now") },
                    { C.wait(app.shellMarker, "Chief tab bar") },
                ])
            },
            Scene(group: g, id: "signout-confirm", args: Self.firstRun, env: Self.mock, signedIn: false, settle: 3) { app in
                C.tap(C.any(app, "setup.sign-out"), "setup sign-out")
            },
            // On a pushed page: the confirmation opens from that page's Sign out, not the root's.
            Scene(group: g, id: "signout-confirm-pushed", args: Self.at("pairMac"), env: Self.mock, signedIn: false, settle: 3) { app in
                C.tap(C.any(app, "setup.sign-out"), "setup sign-out")
            },
        ])
    }

    /// Connect your Mac in every state: no Mac yet, a Mac signed in elsewhere, connecting,
    /// asking, refused, ready, several Macs, and what Continue and Back lead to.
    @MainActor
    func testCaptureConnectYourMac() {
        let g = "C Connect your Mac"
        capture([
            Scene(group: g, id: "pair-mac-waiting", args: Self.at("pairMac", ["-cmux-mobile-setup-no-mac"]), env: Self.mock,
                  signedIn: false, settle: 4),
            Scene(group: g, id: "pair-mac-other-account", args: Self.at("pairMac", ["-cmux-mobile-setup-never-paired"]), env: Self.mock,
                  signedIn: false, settle: 4),
            Scene(group: g, id: "pair-mac-connecting", args: Self.at("pairMac", Self.approval("connecting")), env: Self.mock,
                  signedIn: false, settle: 4),
            Scene(group: g, id: "pair-mac-asking", args: Self.at("pairMac", Self.approval("asking")), env: Self.mock,
                  signedIn: false, settle: 4),
            Scene(group: g, id: "pair-mac-refused", args: Self.at("pairMac", Self.approval("refused")), env: Self.mock,
                  signedIn: false, settle: 4),
            // The link can't reach the Mac, and a pairing that failed for a reason (here a changed Mac key).
            Scene(group: g, id: "pair-mac-unreachable", args: Self.at("pairMac", Self.approval("unreachable")), env: Self.mock,
                  signedIn: false, settle: 4),
            Scene(group: g, id: "pair-mac-failed", args: Self.at("pairMac", Self.approval("failed")), env: Self.mock,
                  signedIn: false, settle: 4),
            Scene(group: g, id: "pair-mac-failed-retry", args: Self.at("pairMac", Self.approval("failed-retry")), env: Self.mock,
                  signedIn: false, settle: 4),
            Scene(group: g, id: "pair-mac-signed-out", args: Self.at("pairMac", Self.approval("signed-out")), env: Self.mock,
                  signedIn: false, settle: 4),
            Scene(group: g, id: "pair-mac-ready", args: Self.at("pairMac", Self.approval("allowed")), env: Self.mock,
                  signedIn: false, settle: 5),
            Scene(group: g, id: "pair-mac-two-macs-asking", args: Self.at("pairMac", Self.approval("asking,connecting")), env: Self.mock,
                  signedIn: false, settle: 4),
            Scene(group: g, id: "pair-mac-two-macs-one-ready", args: Self.at("pairMac", Self.approval("refused,allowed")), env: Self.mock,
                  signedIn: false, settle: 5),
            Scene(group: g, id: "pair-mac-two-macs-unreachable-asking", args: Self.at("pairMac", Self.approval("unreachable,asking")),
                  env: Self.mock, signedIn: false, settle: 4),
            Scene(group: g, id: "pair-mac-failed-ax-text", args: Self.at("pairMac", Self.approval("failed") + Self.axText),
                  env: Self.mock, signedIn: false, settle: 4),
            Scene(group: g, id: "pair-mac-asking-large-text", args: Self.at("pairMac", Self.approval("asking") + Self.largeText),
                  env: Self.mock, signedIn: false, settle: 4),
            Scene(group: g, id: "pair-mac-asking-ax-text", args: Self.at("pairMac", Self.approval("asking") + Self.axText),
                  env: Self.mock, signedIn: false, settle: 4),
            Scene(group: g, id: "pair-mac-ready-ax-text", args: Self.at("pairMac", Self.approval("allowed") + Self.axText),
                  env: Self.mock, signedIn: false, settle: 5),
            Scene(group: g, id: "after-continue-notifications", args: Self.at("pairMac", Self.approval("allowed")), env: Self.mock,
                  signedIn: false, settle: 4) { app in
                C.steps([
                    { C.tap(app.buttons["setup.pair-mac.cta"], "Continue") },
                    { C.wait(app.buttons["Turn on notifications"], "notifications page") },
                ])
            },
            Scene(group: g, id: "after-back-pair-mac", args: Self.at("notifications"), env: Self.mock, signedIn: false, settle: 3) { app in
                C.steps([
                    { C.tap(app.navigationBars.buttons.firstMatch, "Back") },
                    { C.wait(app.buttons["setup.pair-mac.cta"], "Connect your Mac") },
                ])
            },
        ])
    }

    /// Connect your Mac's picture, the field of cells: waiting and ready, the motion sampled
    /// through the pair demo (a Mac appears about 4 s in and allows the phone 3.5 s later; frames
    /// are launch-relative), and at an accessibility text size.
    @MainActor
    func testCaptureConnectYourMacArt() {
        let g = "C2 Connect your Mac art"
        capture([
            Scene(group: g, id: "art-asking", args: Self.at("pairMac", Self.approval("asking")), env: Self.mock,
                  signedIn: false, settle: 4),
            Scene(group: g, id: "art-ready", args: Self.at("pairMac", Self.approval("allowed")), env: Self.mock,
                  signedIn: false, settle: 4),
            Scene(group: g, id: "art-motion", args: ["-cmux-mobile-setup-pair"] + Self.firstRun, env: Self.mock,
                  signedIn: false, settle: 0,
                  frames: [("art-scan-a", 2.6), ("art-scan-b", 3.1), ("art-gap", 4.4), ("art-moment-a", 6.2),
                           ("art-moment-b", 6.8), ("art-moment-c", 7.4), ("art-settled", 11)]),
            Scene(group: g, id: "art-asking-ax-text", args: Self.at("pairMac", Self.approval("asking") + Self.axText),
                  env: Self.mock, signedIn: false, settle: 4),
        ])
    }

    @MainActor
    func testCaptureNotifications() {
        let g = "D Notifications"
        capture([
            Scene(group: g, id: "notifications-real", args: Self.at("notifications"), env: Self.mock, signedIn: false, settle: 3) { app in
                C.wait(C.any(app, "setup.notifications.shot"), "real notifications screenshot")
            },
            Scene(group: g, id: "notifications-large-text", args: Self.at("notifications", Self.largeText), env: Self.mock, signedIn: false, settle: 3),
            Scene(group: g, id: "notifications-ax-text", args: Self.at("notifications", Self.axText), env: Self.mock, signedIn: false, settle: 3),
        ])
    }

    @MainActor
    func testCapturePlans() {
        let g = "E Plans"
        let free = Self.mock.merging(["CMUX_MOBILE_BILLING_DEMO": "free"]) { $1 }
        capture([
            // Pro, yearly: what the page opens on.
            Scene(group: g, id: "plans-pro-yearly", args: Self.at("plan", Self.billingOn), env: free, signedIn: false, settle: 3) { app in
                C.wait(C.any(app, "setup.plans.subscribe"), "Subscribe button")
            },
            Scene(group: g, id: "plans-pro-monthly", args: Self.at("plan", Self.billingOn), env: free, signedIn: false, settle: 3) { app in
                C.steps([
                    { C.wait(C.any(app, "setup.plans.subscribe"), "Subscribe button") },
                    { C.tap(C.any(app, "setup.plans.period.monthly"), "Monthly card") },
                ])
            },
            Scene(group: g, id: "plans-max", args: Self.at("plan", Self.billingOn), env: free, signedIn: false, settle: 3) { app in
                C.steps([
                    { C.wait(C.any(app, "setup.plans.subscribe"), "Subscribe button") },
                    { C.tap(app.segmentedControls.buttons["Max"], "Max tier") },
                ])
            },
            Scene(group: g, id: "plans-large-text", args: Self.at("plan", Self.largeText + Self.billingOn), env: free, signedIn: false, settle: 3) { app in
                C.wait(C.any(app, "setup.plans.subscribe"), "Subscribe button")
            },
            Scene(group: g, id: "plans-ax-text", args: Self.at("plan", Self.axText + Self.billingOn), env: free, signedIn: false, settle: 3) { app in
                C.wait(C.any(app, "setup.plans.subscribe"), "Subscribe button")
            },
            Scene(group: g, id: "after-subscribe-home", args: Self.at("plan", Self.billingOn), env: free, signedIn: false, settle: 3) { app in
                C.steps([
                    { C.tap(C.any(app, "setup.plans.subscribe"), "Subscribe") },
                    { C.wait(app.shellMarker, "Chief after the purchase") },
                ])
            },
            Scene(group: g, id: "after-not-now-home", args: Self.at("plan", Self.billingOn), env: free, signedIn: false, settle: 3) { app in
                C.steps([
                    { C.tap(C.any(app, "setup.plans.free"), "Not now") },
                    { C.wait(app.shellMarker, "Chief") },
                ])
            },
            // Billed on the web: nothing to buy here, so setup moves on by itself.
            Scene(group: g, id: "web-billed-skips", args: Self.at("plan", Self.billingOn), env: Self.mock.merging(["CMUX_MOBILE_BILLING_DEMO": "stripe"]) { $1 },
                  signedIn: false, settle: 3) { app in
                C.wait(app.shellMarker, "Chief")
            },
        ])
    }
}
