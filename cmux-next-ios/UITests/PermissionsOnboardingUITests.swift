import XCTest

/// Setup's permissions page (T14 prototype, `devswitch.onboarding.permissions`) in each of its four variants,
/// on `PermissionsOnboardingDemoRoot`'s fixture: two Macs, stores over an in-memory defaults suite, and stand-ins
/// for iOS's alerts drawn as iOS draws them. After the page, the demo's result screen reads the stores back
/// (each row's accessibility value is the raw state), so a flow checks what the page really wrote.
///
/// `testVariant*` check each variant's controls, `testFlow*` walk each one (recorded with `video`), and
/// `testCapture*` attach every variant and its states in light and dark, at the default, XXXL and
/// accessibility XL text sizes (`uistate~~…` attachments, `UIStateCapture.swift`).
final class PermissionsOnboardingUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase
    private static let variants = ["checklist", "cards", "recommended", "minimal"]
    private static let axText = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"]
    private static let largeText = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryXXXL"]

    /// Each test's wall-clock start and end in the console, so the run's one screen recording (`video`) can be
    /// cut into a clip per flow.
    override func setUp() {
        super.setUp()
        print("PERMFLOW start \(name) \(Date().timeIntervalSince1970)")
    }

    override func tearDown() {
        print("PERMFLOW end \(name) \(Date().timeIntervalSince1970)")
        super.tearDown()
    }

    private static func demo(_ variant: String, _ extra: [String] = []) -> [String] {
        ["-cmux-mobile-permissions-onboarding", variant] + extra
    }

    @MainActor
    private func launch(_ variant: String, _ extra: [String] = [], look: Look = .light) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = look.device
        let app = XCUIApplication()
        app.launchArguments += Self.demo(variant, extra) + ["-cmux-mobile-no-restore", "-cmuxMobile.settings.appearance", look.rawValue]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        XCTAssertTrue(C.any(app, "permissions.page.\(variant)").waitForExistence(timeout: 30), "\(variant) page\n\(app.debugDescription)")
        return app
    }

    /// A beat between steps, so a recording of the flow can be followed (the page has no signal to wait on for it).
    private func beat() { Self.pause(0.7) }

    // MARK: - Each variant's controls

    @MainActor
    func testVariantChecklistShowsEverySwitchOffAndContinue() {
        let app = launch("checklist")
        defer { app.terminate() }
        for permission in ["macFolders", "notifications", "localNetwork", "macSignIns"] {
            let row = app.switches["permissions.toggle.\(permission)"]
            XCTAssertTrue(row.waitForExistence(timeout: 10), "\(permission) switch\n\(app.debugDescription)")
            XCTAssertEqual(row.value as? String, "0", "\(permission) starts off")
        }
        XCTAssertTrue(app.buttons["permissions.continue"].exists)
        XCTAssertTrue(C.label(app, contains: "You can change these in Settings.").exists)
        XCTAssertFalse(C.label(app, contains: "Allow").exists, "no control titled Allow leads to iOS's alert")
    }

    @MainActor
    func testVariantCardsShowsOneCardAtATime() {
        let app = launch("cards")
        defer { app.terminate() }
        XCTAssertTrue(C.any(app, "permissions.cards.progress").waitForExistence(timeout: 10))
        XCTAssertEqual(C.any(app, "permissions.cards.progress").label, "Step 1 of 4")
        XCTAssertTrue(app.buttons["permissions.cards.turn-on"].exists)
        XCTAssertTrue(app.buttons["permissions.cards.not-now"].exists)
        XCTAssertTrue(app.buttons["permissions.cards.skip"].exists, "Skip in the bar")
        XCTAssertTrue(C.label(app, contains: "All folders on your Macs").exists, "the first card is folders")
    }

    @MainActor
    func testVariantRecommendedListsWhatItTurnsOn() {
        let app = launch("recommended")
        defer { app.terminate() }
        for permission in ["macFolders", "notifications", "localNetwork"] {
            XCTAssertTrue(app.buttons["permissions.recommended.details.\(permission)"].waitForExistence(timeout: 10), permission)
        }
        XCTAssertFalse(app.buttons["permissions.recommended.details.macSignIns"].exists, "sign-ins are not recommended")
        XCTAssertTrue(app.buttons["permissions.recommended.use"].exists)
        XCTAssertTrue(app.buttons["permissions.recommended.customize"].exists)
        XCTAssertTrue(app.buttons["permissions.recommended.not-now"].exists)
        XCTAssertFalse(app.switches.firstMatch.exists, "no switches until Customize…")
    }

    @MainActor
    func testVariantMinimalOffersOnlyFolders() {
        let app = launch("minimal")
        defer { app.terminate() }
        XCTAssertTrue(app.switches["permissions.toggle.macFolders"].waitForExistence(timeout: 10))
        for other in ["notifications", "localNetwork", "macSignIns"] {
            XCTAssertFalse(C.any(app, "permissions.toggle.\(other)").exists, "one optional switch: no \(other)")
        }
        XCTAssertTrue(app.buttons["permissions.continue"].exists)
        XCTAssertTrue(app.buttons["permissions.minimal.skip"].exists)
    }

    // MARK: - Flows

    /// Checklist: folders on, Continue: the fixture's `MacFolderAccess.allowsAllMacs` is true, and nothing else
    /// changed (no sign-ins, no iOS alert).
    @MainActor
    func testFlowChecklistFoldersOnThenContinue() {
        let app = launch("checklist")
        defer { app.terminate() }
        beat()
        flip(app, "macFolders")
        XCTAssertEqual(app.switches["permissions.toggle.macFolders"].value as? String, "1")
        beat()
        app.buttons["permissions.continue"].tap()
        XCTAssertTrue(C.any(app, "permissions.demo.result").waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertEqual(value(app, "permissions.demo.folders"), "allowsAllMacs=true")
        XCTAssertEqual(value(app, "permissions.demo.signin.demo-permissions-mbp"), "ask")
        XCTAssertEqual(value(app, "permissions.demo.signin.demo-permissions-studio"), "ask")
        XCTAssertEqual(value(app, "permissions.demo.asked"), "none", "no iOS alert")
        beat()
        attachShot(group: "flow", id: "checklist-after-continue", look: .light, miss: nil)
    }

    /// Checklist: turning Notifications on shows iOS's alert at once; Allow leaves the switch on and fixed.
    @MainActor
    func testFlowChecklistNotificationsAskAtOnce() {
        let app = launch("checklist")
        defer { app.terminate() }
        flip(app, "notifications")
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 10), "iOS's alert as the switch turns on\n\(app.debugDescription)")
        XCTAssertTrue(alert.label.contains("Send You Notifications"), alert.label)
        beat()
        attachShot(group: "flow", id: "checklist-notifications-alert", look: .light, miss: nil)
        alert.buttons["Allow"].firstMatch.tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
        let row = app.switches["permissions.toggle.notifications"]
        XCTAssertEqual(row.value as? String, "1")
        XCTAssertFalse(row.isEnabled, "answered: only iOS Settings changes it now")
        app.buttons["permissions.continue"].tap()
        XCTAssertTrue(C.any(app, "permissions.demo.result").waitForExistence(timeout: 10))
        XCTAssertEqual(value(app, "permissions.demo.notifications"), "on")
        XCTAssertEqual(value(app, "permissions.demo.folders"), "allowsAllMacs=false")
    }

    /// Cards: Turn On folders, Turn On… notifications (Allow), Not Now twice; then the page ends by itself.
    @MainActor
    func testFlowCards() {
        let app = launch("cards")
        defer { app.terminate() }
        let progress = C.any(app, "permissions.cards.progress")
        beat()
        app.buttons["permissions.cards.turn-on"].tap()
        XCTAssertTrue(waitForLabel(progress, "Step 2 of 4"), progress.label)
        beat()
        XCTAssertEqual(app.buttons["permissions.cards.turn-on"].label, "Turn On…", "Turn On… where iOS asks next")
        app.buttons["permissions.cards.turn-on"].tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 10), app.debugDescription)
        beat()
        alert.buttons["Allow"].firstMatch.tap()
        XCTAssertTrue(waitForLabel(progress, "Step 3 of 4"), progress.label)
        beat()
        app.buttons["permissions.cards.not-now"].tap()
        XCTAssertTrue(waitForLabel(progress, "Step 4 of 4"), progress.label)
        beat()
        XCTAssertTrue(C.label(app, contains: "Share Cookies and Site Data on iPhone").exists, "the sign-ins card says what the Mac needs")
        app.buttons["permissions.cards.not-now"].tap()
        XCTAssertTrue(C.any(app, "permissions.demo.result").waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertEqual(value(app, "permissions.demo.folders"), "allowsAllMacs=true")
        XCTAssertEqual(value(app, "permissions.demo.notifications"), "on")
        XCTAssertEqual(value(app, "permissions.demo.local-network"), "notAsked")
        XCTAssertEqual(value(app, "permissions.demo.signin.demo-permissions-mbp"), "ask")
        XCTAssertEqual(value(app, "permissions.demo.asked"), "notifications")
        beat()
    }

    /// Cards: Skip leaves at once and writes nothing.
    @MainActor
    func testFlowCardsSkip() {
        let app = launch("cards")
        defer { app.terminate() }
        app.buttons["permissions.cards.skip"].tap()
        XCTAssertTrue(C.any(app, "permissions.demo.result").waitForExistence(timeout: 10))
        XCTAssertEqual(value(app, "permissions.demo.folders"), "allowsAllMacs=false")
        XCTAssertEqual(value(app, "permissions.demo.asked"), "none")
    }

    /// Recommended: a disclosure shows its details; Use Recommended turns on folders and asks iOS twice (Allow,
    /// then Don't Allow); sign-ins stay on Ask.
    @MainActor
    func testFlowRecommended() {
        let app = launch("recommended")
        defer { app.terminate() }
        beat()
        app.buttons["permissions.recommended.details.macFolders"].tap()
        XCTAssertTrue(C.any(app, "permissions.recommended.detail-text.macFolders").waitForExistence(timeout: 5))
        XCTAssertTrue(C.label(app, contains: "Full Disk Access").exists, "the details say what the Mac must allow")
        beat()
        app.buttons["permissions.recommended.use"].tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 10), "notifications' alert\n\(app.debugDescription)")
        XCTAssertTrue(alert.label.contains("Notifications"), alert.label)
        beat()
        alert.buttons["Allow"].firstMatch.tap()
        XCTAssertTrue(waitForAlert(app, containing: "local network"), "the local network's alert next\n\(app.debugDescription)")
        beat()
        app.alerts.firstMatch.buttons["Don't Allow"].firstMatch.tap()
        XCTAssertTrue(C.any(app, "permissions.demo.result").waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertEqual(value(app, "permissions.demo.folders"), "allowsAllMacs=true")
        XCTAssertEqual(value(app, "permissions.demo.notifications"), "on")
        XCTAssertEqual(value(app, "permissions.demo.local-network"), "off")
        XCTAssertEqual(value(app, "permissions.demo.signin.demo-permissions-mbp"), "ask", "sign-ins are not recommended")
        XCTAssertEqual(value(app, "permissions.demo.asked"), "notifications,localNetwork")
        beat()
    }

    /// Recommended → Customize…: the switches, all off; sign-ins on, Continue: each Mac Always Allow, nothing else.
    @MainActor
    func testFlowRecommendedCustomize() {
        let app = launch("recommended")
        defer { app.terminate() }
        app.buttons["permissions.recommended.customize"].tap()
        let signIns = app.switches["permissions.toggle.macSignIns"]
        XCTAssertTrue(signIns.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(signIns.value as? String, "0")
        flip(app, "macSignIns")
        app.buttons["permissions.continue"].tap()
        XCTAssertTrue(C.any(app, "permissions.demo.result").waitForExistence(timeout: 10))
        XCTAssertEqual(value(app, "permissions.demo.signin.demo-permissions-mbp"), "always")
        XCTAssertEqual(value(app, "permissions.demo.signin.demo-permissions-studio"), "always")
        XCTAssertEqual(value(app, "permissions.demo.folders"), "allowsAllMacs=false")
        XCTAssertEqual(value(app, "permissions.demo.asked"), "none")
    }

    /// Minimal: Skip writes nothing even with the switch on; Continue writes it (Start Over between).
    @MainActor
    func testFlowMinimal() {
        let app = launch("minimal")
        defer { app.terminate() }
        beat()
        flip(app, "macFolders")
        beat()
        app.buttons["permissions.minimal.skip"].tap()
        XCTAssertTrue(C.any(app, "permissions.demo.result").waitForExistence(timeout: 10))
        XCTAssertEqual(value(app, "permissions.demo.folders"), "allowsAllMacs=false", "Skip writes nothing")
        beat()
        app.buttons["permissions.demo.again"].tap()
        XCTAssertTrue(app.switches["permissions.toggle.macFolders"].waitForExistence(timeout: 10))
        flip(app, "macFolders")
        beat()
        app.buttons["permissions.continue"].tap()
        XCTAssertTrue(C.any(app, "permissions.demo.result").waitForExistence(timeout: 10))
        XCTAssertEqual(value(app, "permissions.demo.folders"), "allowsAllMacs=true")
        beat()
    }

    // MARK: - Every variant, every state

    @MainActor
    func testCaptureChecklist() {
        let g = "P1 Checklist"
        capture(sizes(g, "checklist") + [
            Scene(group: g, id: "checklist-switched", args: Self.demo("checklist"), signedIn: false) { app in
                C.steps([{ self.flipped(app, "macFolders") }, { self.flipped(app, "macSignIns") }])
            },
            Scene(group: g, id: "checklist-alert", args: Self.demo("checklist"), signedIn: false) { app in
                C.steps([{ self.flipped(app, "notifications") }, { C.wait(app.alerts.firstMatch, "notifications alert") }])
            },
            Scene(group: g, id: "checklist-answered", args: Self.demo("checklist", ["-cmux-mobile-permissions-notifications", "on",
                                                                                     "-cmux-mobile-permissions-local-network", "off"]),
                  signedIn: false),
            Scene(group: g, id: "checklist-no-macs", args: Self.demo("checklist", ["-cmux-mobile-permissions-macs", "0"]), signedIn: false),
            Scene(group: g, id: "checklist-result", args: Self.demo("checklist"), signedIn: false) { app in
                C.steps([{ self.flipped(app, "macFolders") }, { C.tap(app.buttons["permissions.continue"], "Continue") },
                         { C.wait(C.any(app, "permissions.demo.result"), "result") }])
            },
        ])
    }

    @MainActor
    func testCaptureCards() {
        let g = "P2 Cards"
        capture(sizes(g, "cards") + [
            Scene(group: g, id: "cards-notifications", args: Self.demo("cards"), signedIn: false) { app in
                C.steps([{ C.tap(app.buttons["permissions.cards.turn-on"], "Turn On") },
                         { self.waitForLabel(C.any(app, "permissions.cards.progress"), "Step 2 of 4") ? self.settled() : "no second card" }])
            },
            Scene(group: g, id: "cards-alert", args: Self.demo("cards"), signedIn: false) { app in
                C.steps([{ C.tap(app.buttons["permissions.cards.turn-on"], "Turn On") },
                         { self.waitForLabel(C.any(app, "permissions.cards.progress"), "Step 2 of 4") ? self.settled() : "no second card" },
                         { C.tap(app.buttons["permissions.cards.turn-on"], "Turn On…") },
                         { C.wait(app.alerts.firstMatch, "notifications alert") }])
            },
            Scene(group: g, id: "cards-sign-ins", args: Self.demo("cards"), signedIn: false) { app in
                C.steps([{ C.tap(app.buttons["permissions.cards.not-now"], "Not Now") },
                         { self.waitForLabel(C.any(app, "permissions.cards.progress"), "Step 2 of 4") ? self.settled() : "no second card" },
                         { C.tap(app.buttons["permissions.cards.not-now"], "Not Now") },
                         { self.waitForLabel(C.any(app, "permissions.cards.progress"), "Step 3 of 4") ? self.settled() : "no third card" },
                         { C.tap(app.buttons["permissions.cards.not-now"], "Not Now") },
                         { self.waitForLabel(C.any(app, "permissions.cards.progress"), "Step 4 of 4") ? self.settled() : "no fourth card" }])
            },
            Scene(group: g, id: "cards-sign-ins-ax-text", args: Self.demo("cards", Self.axText), signedIn: false) { app in
                C.steps([{ C.tap(app.buttons["permissions.cards.not-now"], "Not Now") },
                         { self.waitForLabel(C.any(app, "permissions.cards.progress"), "Step 2 of 4") ? self.settled() : "no second card" },
                         { C.tap(app.buttons["permissions.cards.not-now"], "Not Now") },
                         { self.waitForLabel(C.any(app, "permissions.cards.progress"), "Step 3 of 4") ? self.settled() : "no third card" },
                         { C.tap(app.buttons["permissions.cards.not-now"], "Not Now") },
                         { self.waitForLabel(C.any(app, "permissions.cards.progress"), "Step 4 of 4") ? self.settled() : "no fourth card" }])
            },
        ])
    }

    @MainActor
    func testCaptureRecommended() {
        let g = "P3 Recommended"
        capture(sizes(g, "recommended") + [
            Scene(group: g, id: "recommended-details", args: Self.demo("recommended"), signedIn: false) { app in
                C.steps([{ C.tap(app.buttons["permissions.recommended.details.macFolders"], "folders' disclosure") },
                         { C.wait(C.any(app, "permissions.recommended.detail-text.macFolders"), "folders' details") }])
            },
            Scene(group: g, id: "recommended-details-ax-text", args: Self.demo("recommended", Self.axText), signedIn: false) { app in
                // At accessibility sizes the row starts under the bottom buttons: scrolled clear first, so the tap
                // opens it instead of landing on Use Recommended.
                C.steps([{ self.reveal(app, app.buttons["permissions.recommended.details.macFolders"],
                                       above: app.buttons["permissions.recommended.use"], "folders' disclosure") },
                         { C.tap(app.buttons["permissions.recommended.details.macFolders"], "folders' disclosure") },
                         { C.wait(C.any(app, "permissions.recommended.detail-text.macFolders"), "folders' details") }])
            },
            Scene(group: g, id: "recommended-customize", args: Self.demo("recommended"), signedIn: false) { app in
                C.steps([{ C.tap(app.buttons["permissions.recommended.customize"], "Customize…") },
                         { C.wait(app.switches["permissions.toggle.macSignIns"], "the switches") }])
            },
            Scene(group: g, id: "recommended-alert", args: Self.demo("recommended"), signedIn: false) { app in
                C.steps([{ C.tap(app.buttons["permissions.recommended.use"], "Use Recommended") },
                         { C.wait(app.alerts.firstMatch, "notifications alert") }])
            },
            Scene(group: g, id: "recommended-result", args: Self.demo("recommended", ["-cmux-mobile-permissions-answer", "allow"]),
                  signedIn: false) { app in
                C.steps([{ C.tap(app.buttons["permissions.recommended.use"], "Use Recommended") },
                         { C.wait(C.any(app, "permissions.demo.result"), "result", timeout: 20) },
                         { self.alertGone(app) }])
            },
        ])
    }

    @MainActor
    func testCaptureMinimal() {
        let g = "P4 Minimal"
        capture(sizes(g, "minimal") + [
            Scene(group: g, id: "minimal-on", args: Self.demo("minimal"), signedIn: false) { app in self.flipped(app, "macFolders") },
        ])
    }

    /// A variant's first screen at the default size, XXXL and accessibility XL text.
    @MainActor
    private func sizes(_ group: String, _ variant: String) -> [Scene] {
        let ready: @MainActor (XCUIApplication) -> String? = { app in C.wait(C.any(app, "permissions.page.\(variant)"), "\(variant) page") }
        return [
            Scene(group: group, id: variant, args: Self.demo(variant), signedIn: false, reach: ready),
            Scene(group: group, id: "\(variant)-large-text", args: Self.demo(variant, Self.largeText), signedIn: false, reach: ready),
            Scene(group: group, id: "\(variant)-ax-text", args: Self.demo(variant, Self.axText), signedIn: false, reach: ready),
            // The bottom of the page at accessibility XL: the page scrolls, nothing is cut off.
            Scene(group: group, id: "\(variant)-ax-text-scrolled", args: Self.demo(variant, Self.axText), signedIn: false) { app in
                C.steps([{ ready(app) }, { C.scrollDown(app, times: 3) }])
            },
        ]
    }

    // MARK: - Helpers

    /// The last stand-in alert has finished leaving (the result screen shows while it animates out).
    @MainActor
    private func alertGone(_ app: XCUIApplication) -> String? {
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if !app.alerts.firstMatch.exists {
                Self.pause(0.5)
                return nil
            }
            Self.pause(0.2)
        }
        return "an alert stays up over the result"
    }

    /// Scrolls the page a little at a time until `element` sits wholly above `bar` (the bottom buttons).
    @MainActor
    private func reveal(_ app: XCUIApplication, _ element: XCUIElement, above bar: XCUIElement, _ what: String) -> String? {
        guard element.waitForExistence(timeout: 20), bar.waitForExistence(timeout: 5) else { return "no \(what)" }
        for _ in 0..<8 {
            if C.onScreen(element), element.frame.maxY <= bar.frame.minY - 4 { return nil }
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)))
            Self.pause(0.4)
        }
        return "\(what) stays under the bottom buttons"
    }

    /// A capture step's pause for a card's slide to finish (two cards are on screen while it runs).
    private func settled() -> String? {
        Self.pause(0.7)
        return nil
    }

    /// Flips a permission's switch: the switch itself, at the row's trailing end (its label takes no tap).
    @MainActor
    private func flip(_ app: XCUIApplication, _ permission: String) {
        XCTAssertNil(flipped(app, permission))
    }

    @MainActor
    private func flipped(_ app: XCUIApplication, _ permission: String) -> String? {
        let row = app.switches["permissions.toggle.\(permission)"].firstMatch
        guard row.waitForExistence(timeout: 15) else { return "no \(permission) switch" }
        let before = row.value as? String
        let inner = row.switches.firstMatch
        if inner.exists, inner.frame != row.frame {
            inner.tap()
        } else {
            row.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5)).withOffset(CGVector(dx: -30, dy: 0)).tap()
        }
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if row.value as? String != before || app.alerts.firstMatch.exists { return nil }
            Self.pause(0.2)
        }
        return "the \(permission) switch did not flip"
    }

    @MainActor
    private func value(_ app: XCUIApplication, _ id: String) -> String? {
        let element = C.any(app, id)
        _ = element.waitForExistence(timeout: 5)
        return element.value as? String
    }

    @MainActor
    private func waitForLabel(_ element: XCUIElement, _ label: String, timeout: TimeInterval = 8) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if element.exists, element.label == label { return true }
            Self.pause(0.2)
        }
        return false
    }

    @MainActor
    private func waitForAlert(_ app: XCUIApplication, containing text: String, timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let alert = app.alerts.firstMatch
            if alert.exists, alert.label.localizedCaseInsensitiveContains(text) { return true }
            Self.pause(0.25)
        }
        return false
    }
}
