import Foundation

/// Small changes to a scenario's sample data, so the states a scenario alone does not reach can be
/// put on screen: a Chiefs list with no pinned Chief, an account with one Mac, Macs with no
/// workspace. Launch arguments, DEBUG only, next to `-cmux-fixture SCENARIO` (README, "Launch
/// arguments"):
///
/// | Argument | What changes |
/// |---|---|
/// | `-cmux-fixture-pins NO` | No Chief is pinned: the list starts with a row, no tiles. |
/// | `-cmux-fixture-macs 1` | Only the first N sample Macs (1: the connected one alone; 0: none). |
/// | `-cmux-fixture-workspaces NO` | The Macs have no workspaces. |
public struct FixtureOptions: Sendable, Equatable {
    /// Pinned Chiefs stay pinned.
    public var pins: Bool
    /// How many of the sample Macs the account has (nil: the scenario's own).
    public var macs: Int?
    /// The Macs have workspaces.
    public var workspaces: Bool

    public init(pins: Bool = true, macs: Int? = nil, workspaces: Bool = true) {
        self.pins = pins
        self.macs = macs
        self.workspaces = workspaces
    }

    /// What the launch arguments ask for (nothing in a release build).
    public static func atLaunch(_ defaults: UserDefaults = .standard) -> FixtureOptions {
        var options = FixtureOptions()
        #if DEBUG
        if defaults.object(forKey: "cmux-fixture-pins") != nil { options.pins = defaults.bool(forKey: "cmux-fixture-pins") }
        if let macs = defaults.string(forKey: "cmux-fixture-macs").flatMap(Int.init) { options.macs = max(0, macs) }
        if defaults.object(forKey: "cmux-fixture-workspaces") != nil {
            options.workspaces = defaults.bool(forKey: "cmux-fixture-workspaces")
        }
        #endif
        return options
    }
}
