import Foundation

/// Whether the app shows the Feed: its tab, its screen, every way into it (a notification tap, a
/// saved tab, a launch tab, a demo) and the reads only it needs (the Feed's saved copy on disk,
/// finished turns' cards and their whole replies, the Mac app's own Feed requests).
///
/// Hidden everywhere for now (Aziz, 2026-12-03: "let's hide feed for now, it only goes into dev
/// builds from now on.", then "let's hide the feed tab from the ios app too, since it's
/// incomplete."). The code stays and keeps being worked on: a DEV build turns it on with the
/// developer switch `features.feed` (Settings > Developer > Switches, `cmux-dev://switch`,
/// `scripts/switch.sh`), live. Release builds (TestFlight, App Store) ignore the switch and
/// stay at ``feedShipped``.
///
/// Code that decides a route, a tab or a load takes the value as a parameter
/// (`ShellModel.feedEnabled`, `LiveCoordinator`'s and `LiveFeed`'s overrides) so tests run both
/// decisions in a DEBUG test build.
public enum FeedGate {
    /// What Release builds use: false. Turning the Feed back on for everyone is this value alone.
    public static let feedShipped = false

    /// The DEBUG developer switch (``DevSwitches``): `devswitch.features.feed`, `off` or `on`.
    public static let switchName = "features.feed"

    /// The catalog entry: off by default, as ``feedShipped``.
    public static let devSwitch = DevSwitch(switchName, title: "Feed", default: feedShipped ? "on" : "off", [
        "off": "Off (hidden, as Release)", "on": "On (tab, routes and loads)",
    ])

    /// Whether this build is a developer build (Debug, Demo), where the switch applies. Release,
    /// Production, TestFlight and AppStore builds have no `DEBUG` and ignore it.
    #if DEBUG
    public static let readsDevSwitch = true
    #else
    public static let readsDevSwitch = false
    #endif

    /// Whether the Feed shows in this process now.
    public static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        isEnabled(stored: defaults.string(forKey: devSwitch.key))
    }

    /// The decision, pure: a release build always ``feedShipped``; a developer build the switch's
    /// `on` or `off`, and ``feedShipped`` for no or an unknown value.
    public static func isEnabled(stored: String?, readsDevSwitch: Bool = readsDevSwitch) -> Bool {
        guard readsDevSwitch else { return feedShipped }
        switch stored {
        case "on": return true
        case "off": return false
        default: return feedShipped
        }
    }
}

// trunk-smoke (2026-12-04): a comment-only commit that proves the ios-next/trunk workflow end to end; reverted right after.
