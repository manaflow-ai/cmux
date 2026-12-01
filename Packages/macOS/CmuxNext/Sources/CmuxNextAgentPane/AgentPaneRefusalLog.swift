import Foundation

/// Field names for a refusal's cause in the app log (the gesture checks, AgentPaneGestureIntent.swift).
/// Privacy: a cause names fields, never a value, prompt text or token.
nonisolated enum AgentPaneRefusalLog {
    /// The most field names one cause lists, and the most characters of each.
    static let maximumNames = 8
    static let maximumNameLength = 64

    /// Field names for a cause: sorted, at most ``maximumNames``, each at most ``maximumNameLength``
    /// characters.
    static func names(_ keys: some Sequence<String>) -> String {
        let sorted = keys.sorted()
        var shown = sorted.prefix(maximumNames).map(bounded)
        if sorted.count > maximumNames { shown.append("+\(sorted.count - maximumNames)") }
        return "[" + shown.joined(separator: ", ") + "]"
    }

    private static func bounded(_ name: String) -> String {
        name.count > maximumNameLength ? String(name.prefix(maximumNameLength)) + "…" : name
    }
}
