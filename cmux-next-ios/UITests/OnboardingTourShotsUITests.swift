import XCTest

/// The intro's screenshots (setup's first page: a strip of real cmux screens): the app's
/// own screens on mock data, in light and dark, attached as `uistate~~tour~~<page>~~<look>`.
/// The page's images are cropped from them (`OnboardingTour*` in CmuxMobileOnboarding's
/// asset catalog), so the intro shows what the person will get. The browser's page is
/// cmux.com, live (Aziz 2026-12-02: "use cmux.com for the browser website"). The terminal's
/// picture is not taken here: it is a real Codex session in a cmux NEXT Mac app, opened from a simulator
/// on the same Mac (2026-12-03, a tagged dev Mac build at feat-cmux-next 0fe6b5fc).
/// Its composer was then redrawn without the voice button, which Release builds hide (App Review,
/// 2026-12-05): the message field moved left into the button's place, nothing else changed. The agent
/// and chief pictures were retaken then too (`shots statusbar=clean agent=... chief=...`).
/// The asset catalog's copies have the clean 9:41 status bar, which a UI test can't set: the same
/// scene as a fleet `shots` step, e.g. `cmux-next-ios-sim.sh shots statusbar=clean
/// browser=SHOT_WAIT=15,CMUX_MOBILE_DEMO_BROWSER_URL=https://cmux.com,CMUX_MOBILE_DEMO_BROWSER_QUERY=demo,
/// -cmux-mobile-demo,ws-browser-idle`.
final class OnboardingTourShotsUITests: UIStateCaptureCase {
    @MainActor
    func testTourScreens() {
        let g = "tour"
        capture([
            Scene(group: g, id: "terminal", args: ["-cmux-mobile-demo", "ws-terminal-idle"], settle: 6),
            Scene(group: g, id: "agent", args: ["-cmux-mobile-demo", "ws-agent-idle"], settle: 6),
            Scene(group: g, id: "chief", args: ["-cmux-mobile-demo", "chief-open"], settle: 6),
            Scene(group: g, id: "browser", args: ["-cmux-mobile-demo", "ws-browser-idle"],
                  env: ["CMUX_MOBILE_DEMO_BROWSER_URL": "https://cmux.com/?demo"], settle: 6) { app in
                // The live page has loaded once its line under the headline shows. `?demo` holds cmux.com's
                // typed headline on "multitasking", with no cursor, so both looks say the same.
                let line = app.webViews.staticTexts
                    .matching(NSPredicate(format: "label CONTAINS[c] %@", "native macOS terminal")).firstMatch
                guard line.waitForExistence(timeout: 40) else { return "cmux.com did not load" }
                // keep: the page's images arrive after its text, and nothing on screen marks them done.
                Self.pause(4)
                return nil
            },
        ])
    }
}
