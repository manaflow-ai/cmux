import Foundation

/// Whether this build has the Feed: its tab, its screen, every way into it (a notification tap,
/// a saved tab, a demo) and the reads only it needs (the Feed's saved copy on disk, the finished
/// turns' cards and their whole replies, the Mac app's own Feed requests).
///
/// DEV builds only for now (Aziz, 2026-12-03: "let's hide feed for now, it only goes into dev
/// builds from now on."). The code stays and keeps being worked on in DEV; Release builds
/// (TestFlight, App Store) leave every entry point out. Decided at compile time from the same
/// condition the app's other DEV-only code uses: `DEBUG`, which the Debug and Demo
/// configurations set (`project.yml`, `scripts/demo-build.sh`) and Release, Production,
/// TestFlight and AppStore never do. `BillingGate.readsDevSwitch` reads the same condition.
///
/// Code that decides a route or a tab takes the value as a parameter (`ShellModel.feedEnabled`,
/// `LiveCoordinator.feedEnabled`) so tests run the Release decision in a DEBUG test build.
public enum FeedGate {
    #if DEBUG
    public static let feedEnabled = true
    #else
    public static let feedEnabled = false
    #endif
}
