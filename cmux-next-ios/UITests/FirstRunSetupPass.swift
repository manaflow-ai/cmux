import XCTest

extension XCUIApplication {
    /// Mock data's first run, the way a person passes it: the greeting → Get started, the intro → Skip, "Choose a space"
    /// → `team` (or `pick`), then Connect your Mac and notifications → their quiet button when
    /// they show. Setup ends on the Chief tab. Returns at once when setup is already done (no setup page
    /// within `appearTimeout`).
    @MainActor
    func passFirstRunSetup(team: String = "Manaflow", appearTimeout: TimeInterval = 10,
                           pick: ((XCUIApplication) -> Void)? = nil) {
        let intro = buttons["setup.intro.continue"]
        let hello = buttons["setup.hello.continue"]
        let choose = scrollViews["setup.teams.choose"]
        guard waitForSetupStart(timeout: appearTimeout) || choose.exists else { return }
        leaveHello()
        if intro.waitForExistence(timeout: hello.exists ? 5 : 0) { leaveIntro() }
        if choose.waitForExistence(timeout: 10) {
            if let pick { pick(self) } else { buttons[team].firstMatch.tap() }
        }
        // Whatever setup still asks, until the shell (the Chief tab) shows.
        let deadline = Date().addingTimeInterval(8)
        while !tabBars.firstMatch.exists, Date() < deadline {
            if !tapLaterSetupPage() { _ = tabBars.firstMatch.waitForExistence(timeout: 0.5) }
        }
    }

    /// One poll of ``passFirstRunSetup``'s pages, for a wait that taps whichever shows.
    @MainActor
    func tapFirstRunSetupPage(team: String = "Manaflow") {
        let hello = buttons["setup.hello.continue"]
        let intro = buttons["setup.intro.continue"]
        let team = buttons[team].firstMatch
        if hello.exists, hello.isHittable { hello.tap() }
        else if intro.exists, intro.isHittable { leaveIntro() }
        else if scrollViews["setup.teams.choose"].exists, team.exists, team.isHittable { team.tap() }
        else { _ = tapLaterSetupPage() }
    }

    /// Setup's first page showed: the greeting, or the intro (a plan or capture without the greeting).
    @MainActor
    func waitForSetupStart(timeout: TimeInterval) -> Bool {
        let hello = buttons["setup.hello.continue"]
        let intro = buttons["setup.intro.continue"]
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if hello.exists || intro.exists { return true }
            _ = hello.waitForExistence(timeout: 0.5)
        } while Date() < deadline
        return hello.exists || intro.exists
    }

    /// Leaves setup's greeting (Get started), when it shows, for the intro.
    @MainActor
    func leaveHello() {
        let hello = buttons["setup.hello.continue"]
        guard hello.exists, hello.isHittable else { return }
        hello.tap()
        _ = buttons["setup.intro.continue"].waitForExistence(timeout: 5)
    }

    /// Leaves the intro's strip: Skip in the navigation bar, else Continue until the strip leaves
    /// (Continue moves page by page and leaves from the last page, where Skip hides).
    @MainActor
    func leaveIntro() {
        let skip = buttons["setup.intro.skip"]
        if skip.waitForExistence(timeout: 2), skip.isHittable {
            skip.tap()
            return
        }
        let next = buttons["setup.intro.continue"]
        for _ in 0...4 where next.exists {
            next.tap()
            _ = next.waitForNonExistence(timeout: 1.5)
        }
    }

    /// Connect your Mac's button (Continue or Not now) or notifications' Not now, when on screen.
    @MainActor
    private func tapLaterSetupPage() -> Bool {
        let pair = buttons["setup.pair-mac.cta"]
        let notNow = buttons["setup.notifications.not-now"]
        if pair.exists, pair.isHittable { pair.tap(); return true }
        if notNow.exists, notNow.isHittable { notNow.tap(); return true }
        return false
    }
}
