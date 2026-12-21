#if os(iOS) && DEBUG
import Foundation

/// `-cmux-mobile-demo banner-visit`: the connection banner comes over Workspaces soon after launch and
/// goes again, as on every launch that dials a Mac ("Connecting…", then the rows are live). The list
/// must give the banner's room back (WorkspacesTopGapUITests). `CMUX_MOBILE_DEMO_BANNER_SECONDS` is how
/// long it stays (default 2.5).
extension DemoDriver {
    nonisolated static let bannerVisitNames: Set<String> = ["banner-visit"]

    func bannerVisit() async {
        shell.tab = .workspaces
        let seconds = ProcessInfo.processInfo.environment["CMUX_MOBILE_DEMO_BANNER_SECONDS"].flatMap(Double.init) ?? 2.5
        shell.store.isOffline = true
        try? await Task.sleep(for: .seconds(seconds))
        shell.store.isOffline = false
    }
}
#endif
