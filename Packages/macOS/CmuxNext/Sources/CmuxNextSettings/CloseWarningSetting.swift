/// `app.warnBeforeClosingTab` and `app.warnBeforeClosingAgentSession`, the
/// keys classic uses (#17430). Closing a tab or a workspace asks once while
/// a terminal runs a program; an agent at work in a terminal gets its own
/// question and its own toggle. Both are on when unset or invalid; the
/// question's "Don't ask again" turns its toggle off. `app.closeAgentChat`
/// says what closing an agent chat tab does to its session (keep, end, ask).
nonisolated extension CmuxConfigSnapshot {
    /// `app.warnBeforeClosingTab`.
    public var warnBeforeClosingTab: Bool { root.value(at: Self.warnBeforeClosingTabPath)?.boolValue ?? Self.warnBeforeClosingTabDefault }
    /// `app.warnBeforeClosingAgentSession`.
    public var warnBeforeClosingAgentSession: Bool { root.value(at: Self.warnBeforeClosingAgentSessionPath)?.boolValue ?? Self.warnBeforeClosingAgentSessionDefault }
    /// `app.closeAgentChat`; unset or invalid keeps the session running (the default).
    public var closeAgentChat: AgentChatCloseSession {
        root.value(at: Self.closeAgentChatPath)?.stringValue.flatMap(AgentChatCloseSession.init(rawValue:)) ?? Self.closeAgentChatDefault
    }

    /// One diagnostic per close warning key set to something other than a bool, and for a
    /// `app.closeAgentChat` that is not one of its choices.
    static func closeWarningDiagnostics(_ root: JSONValue) -> [SettingsDiagnostic] {
        let warnings = [warnBeforeClosingTabPath, warnBeforeClosingAgentSessionPath].compactMap { path -> SettingsDiagnostic? in
            guard let value = root.value(at: path), value.boolValue == nil else { return nil }
            return SettingsDiagnostic(kind: .invalidValue, path: path.joined(separator: "."), message: "expected true or false")
        }
        guard let chat = root.value(at: closeAgentChatPath), chat.stringValue.flatMap(AgentChatCloseSession.init(rawValue:)) == nil else { return warnings }
        let choices = AgentChatCloseSession.allCases.map(\.rawValue).joined(separator: ", ")
        return warnings + [SettingsDiagnostic(kind: .invalidValue, path: closeAgentChatPath.joined(separator: "."), message: "expected one of \(choices)")]
    }
}
