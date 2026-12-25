public import Foundation
import CmuxNextCompat

/// A ``SettingsFileValues`` kept on disk, so a "put it all back" survives the app quitting, crashing or
/// relaunching for an update before it ran (the Live Tour's own setup, cmux 2.0 onboarding).
nonisolated extension SettingsFileValues {
    private struct Stored: Codable {
        struct Value: Codable {
            var path: [String]
            var value: JSONValue
        }

        var version = 1
        var paths: [[String]]
        var values: [Value]
        var presentParents: [[String]]
    }

    /// The values as JSON, for ``init(stored:)``.
    public func stored() throws -> Data {
        let stored = Stored(
            paths: paths,
            values: paths.compactMap { path in values[path].map { Stored.Value(path: path, value: $0) } },
            presentParents: presentParents.sorted { $0.lexicographicallyPrecedes($1) }
        )
        return try JSONCoders.encode(stored)
    }

    /// The values ``stored()`` wrote.
    public init(stored data: Data) throws {
        let stored = try JSONCoders.decode(Stored.self, from: data)
        var values: [[String]: JSONValue] = [:]
        for value in stored.values { values[value.path] = value.value }
        self.init(values: values, paths: stored.paths, presentParents: Set(stored.presentParents))
    }
}
