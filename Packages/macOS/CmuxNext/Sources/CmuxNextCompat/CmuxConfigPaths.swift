public import Foundation

/// Resolves cmux NEXT's default configuration file URL without depending on `CmuxNextSettings`.
public nonisolated enum CmuxConfigPaths {
    public static let overrideKey = "CMUX_NEXT_CONFIG_FILE"

    /// Default path to `cmux-next.json`, honoring `CMUX_NEXT_CONFIG_FILE` when set.
    public static func defaultConfigURL(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let path = environment[overrideKey], !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        return home.appending(path: ".config/\(BuildStatePaths.nextFolder)/cmux-next.json")
    }
}
