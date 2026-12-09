import XCTest

extension XCUIApplication {
    /// Mock data's first run, the way a person passes it: the intro → Skip, "Choose a space"
    /// → `team` (or `pick`), then Connect your Mac and notifications → their quiet button when
    /// they show. Setup ends on the Chief tab. Returns at once when setup is already done (no setup page
    /// within `appearTimeout`).
    @MainActor
    func passFirstRunSetup(team: String = "Manaflow", appearTimeout: TimeInterval = 10,
                           pick: ((XCUIApplication) -> Void)? = nil) {
        let intro = buttons["setup.intro.continue"]
        let choose = scrollViews["setup.teams.choose"]
        guard intro.waitForExistence(timeout: appearTimeout) || choose.exists else { return }
        if intro.exists { leaveIntro() }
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
        let intro = buttons["setup.intro.continue"]
        let team = buttons[team].firstMatch
        if intro.exists, intro.isHittable { leaveIntro() }
        else if scrollViews["setup.teams.choose"].exists, team.exists, team.isHittable { team.tap() }
        else { _ = tapLaterSetupPage() }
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
