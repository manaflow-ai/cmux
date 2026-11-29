import XCTest

/// The intro's screenshots (setup's first page: a strip of real cmux screens): the app's
/// own screens on mock data, in light and dark, attached as `uistate~~tour~~<page>~~<look>`.
/// The page's images are cropped from them (`OnboardingTour*` in CmuxMobileOnboarding's
/// asset catalog), so the intro shows what the person will get.
final class OnboardingTourShotsUITests: UIStateCaptureCase {
    @MainActor
    func testTourScreens() {
        let g = "tour"
        capture([
            Scene(group: g, id: "terminal", args: ["-cmux-mobile-demo", "ws-terminal-idle"], settle: 6),
            Scene(group: g, id: "agent", args: ["-cmux-mobile-demo", "ws-agent-idle"], settle: 6),
            Scene(group: g, id: "chief", args: ["-cmux-mobile-demo", "chief-open"], settle: 6),
            Scene(group: g, id: "browser", args: ["-cmux-mobile-demo", "ws-browser-idle"], settle: 6),
        ])
    }
}
