import XCTest

/// The intro's screenshots (setup's first page: a strip of real cmux screens): the app's
/// own screens on mock data, in light and dark, attached as `uistate~~tour~~<page>~~<look>`.
/// The page's images are cropped from them (`OnboardingTour*` in CmuxMobileOnboarding's
/// asset catalog), so the intro shows what the person will get. The browser's page is
/// `TourDevSite`, served by this test.
final class OnboardingTourShotsUITests: UIStateCaptureCase {
    @MainActor
    func testTourScreens() async throws {
        let site = try await TourDevSite.start()
        defer { site.stop() }
        let g = "tour"
        capture([
            Scene(group: g, id: "terminal", args: ["-cmux-mobile-demo", "ws-terminal-idle"], ready: .clock(6)),
            Scene(group: g, id: "agent", args: ["-cmux-mobile-demo", "ws-agent-idle"], ready: .clock(6)),
            Scene(group: g, id: "chief", args: ["-cmux-mobile-demo", "chief-open"], ready: .clock(6)),
            Scene(group: g, id: "browser", args: ["-cmux-mobile-demo", "ws-browser-idle"],
                  env: ["CMUX_MOBILE_DEMO_BROWSER_URL": site.address], ready: .clock(6)),
        ])
    }
}
