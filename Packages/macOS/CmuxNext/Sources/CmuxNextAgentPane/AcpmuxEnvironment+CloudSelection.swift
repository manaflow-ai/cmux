/// The app's resolved Cloud selection (`AppDelegate` writes these onto `AppEnvironment.terminalEnvironment`,
/// not `LaunchIdentity.current().terminalEnvironment`), forwarded into acpmux's launch environment so
/// built-in `cmux` models discovery resolves the same platform origin as terminals and Cloud ops.
nonisolated extension AcpmuxEnvironment {
    public static let cloudSelectionKeys = [
        "CMUX_PLATFORM_ORIGIN",
        "CMUX_NEXT_CLOUD_BACKEND",
        "CMUX_NEXT_CLOUD_ENV",
    ]

    public static func cloudSelectionEnvironment(from terminalEnvironment: [String: String]) -> [String: String] {
        var selected: [String: String] = [:]
        for key in cloudSelectionKeys {
            if let value = terminalEnvironment[key], !value.isEmpty {
                selected[key] = value
            }
        }
        return selected
    }
}
