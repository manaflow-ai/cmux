import Foundation

/// What VoiceOver says for a file's or a change set's line counts ("29 additions, 0 deletions"),
/// from the AgentChat catalog: the native-drawn rows built these in English.
enum ChatSpokenCounts {
    /// The module's catalog bundle, for tests (a test target can't name another module's `Bundle.module`).
    static var catalogBundle: Bundle { .module }

    static func counts(additions: Int, deletions: Int) -> String {
        String(localized: "\(additions) additions", bundle: .module) + ", " + String(localized: "\(deletions) deletions", bundle: .module)
    }

    /// "Edited dial.rs, 3 additions, 1 deletion. Open diff" (or "Created …").
    static func fileOpenDiff(created: Bool, name: String, additions: Int, deletions: Int) -> String {
        let counts = counts(additions: additions, deletions: deletions)
        return created
            ? String(localized: "mobile.agentChat.ax.createdFile", defaultValue: "Created \(name), \(counts). Open diff", bundle: .module)
            : String(localized: "mobile.agentChat.ax.editedFile", defaultValue: "Edited \(name), \(counts). Open diff", bundle: .module)
    }

    /// A disclosure row's VoiceOver value: "Expanded" or "Collapsed".
    static func disclosure(open: Bool) -> String {
        open
            ? String(localized: "mobile.agentChat.ax.expanded", defaultValue: "Expanded", bundle: .module)
            : String(localized: "mobile.agentChat.ax.collapsed", defaultValue: "Collapsed", bundle: .module)
    }

    /// The edited-files card's header: "3 files changed, 40 additions, 2 deletions. Review".
    static func review(_ title: String, additions: Int, deletions: Int) -> String {
        let counts = counts(additions: additions, deletions: deletions)
        return String(localized: "mobile.agentChat.ax.reviewChanges", defaultValue: "\(title), \(counts). Review", bundle: .module)
    }
}
