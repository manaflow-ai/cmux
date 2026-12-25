public import Foundation

/// The daemon run (`personInstance`) this app last keyed on each machine, kept across launches. The key
/// itself lives in memory only, so after a relaunch the app must key a new run; this id, which the
/// daemon tells every client, says that the run it replaces was the app's own and not another Mac's.
/// It grants nothing: only the key answers a prompt.
public struct RemoteKeyedRuns {
    private let defaults: UserDefaults
    private static let key = "cmuxNext.remote.keyedRuns.v1"

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    public func instance(machine: String) -> String? { runs[machine] }

    public func remember(_ instance: String, machine: String) {
        var runs = runs
        runs[machine] = instance
        defaults.set(runs, forKey: Self.key)
    }

    private var runs: [String: String] { defaults.dictionary(forKey: Self.key) as? [String: String] ?? [:] }
}
