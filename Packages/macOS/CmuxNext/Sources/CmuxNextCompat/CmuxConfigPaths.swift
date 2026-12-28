public import Foundation

/// Resolves cmux NEXT's default configuration file URL without depending on `CmuxNextSettings`.
public nonisolated struct CmuxConfigPaths: Sendable, Hashable {
    public static let overrideKey = "CMUX_NEXT_CONFIG_FILE"

    /// Resolved path to `cmux-next.json`.
    public let configURL: URL

    public init(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        if let path = environment[Self.overrideKey], !path.isEmpty {
            configURL = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        } else {
            configURL = home.appending(path: ".config/\(BuildStatePaths.nextFolder)/cmux-next.json")
        }
    }

    /// Default path to `cmux-next.json`, honoring `CMUX_NEXT_CONFIG_FILE` when set.
    public static func defaultConfigURL(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        Self(home: home, environment: environment).configURL
    }
}
