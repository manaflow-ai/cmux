public import AppKit
public import CmuxNextAgentIntegrations
import CmuxNextDesign
public import CmuxNextSettings

/// The toast of ``AgentResumeOffers``: "Turn on resume for Antigravity?" when an agent CLI
/// without cmux's hooks starts in a terminal (the daemon's `agent-resume-offer`). Turn On installs
/// its hooks, Never for Antigravity stops asking about it, and closing it (or letting it time out)
/// is Not Now: the next start asks again. "Don't ask for any agent" is Settings > Agents
/// (`sessions.askAgentResume`), where the per-agent choices are too.
extension AgentResumeOffers {
    /// Offers shown as toasts in `window()`; `cli` is the bundled CLI that runs
    /// `agent hook install`. Hand it the daemon's offers with ``follow(_:)``.
    public convenience init(toastsIn window: @escaping @MainActor () -> NSWindow?, settings: SettingsController,
                            cli: @escaping @MainActor () async -> URL?) {
        self.init(
            install: { agent in await Self.install(agent, cli: await cli()) },
            never: { [weak settings] agent in if let settings { await Self.never(agent, in: settings) } },
            present: { offers, answer in Self.present(offers, in: window(), answer: answer) },
            report: { offers, outcome in Self.report(offers, outcome, in: window()) })
    }

    /// The question as a toast: one for every agent waiting ("Turn on resume for OpenCode and Pi?"), why in its
    /// details, Turn On and Never for <names>. One id for every offer, so a new agent replaces the question in
    /// place instead of stacking a second toast.
    static func toast(_ offers: [Offer]) -> CmuxToast {
        let names = AgentResumeStrings.list(offers.map(\.name))
        return CmuxToast(id: "agentResumeOffer", kind: "agentResumeOffer", message: AgentResumeStrings.ask(names),
                         detail: offers.count == 1 ? AgentResumeStrings.why(names) : AgentResumeStrings.whyMany, action: CmuxToast.Action(title: AgentResumeStrings.turnOn),
                         secondaryAction: CmuxToast.Action(title: AgentResumeStrings.never(names)),
                         duration: .seconds(20), cause: .background)
    }

    /// Shows the question for `offers` in `window`; with none, it is Not Now (asked again at the next start).
    static func present(_ offers: [Offer], in window: NSWindow?, center: CmuxToastCenter = .shared,
                        answer: @escaping @MainActor (Answer) -> Void) {
        guard let window else { return answer(.notNow) }
        let handle = center.show(toast(offers), in: window)
        handle.onAction = { answer(.turnOn) }
        handle.onSecondaryAction = { answer(.never) }
        // Closed, timed out or replaced: Not Now (a replaced question's answer is ignored: the bigger one
        // asks). A button already answered (reason `action`).
        handle.onDismiss = { reason in if reason != .action { answer(.notNow) } }
    }

    /// What Turn On did: a short notice, the CLIs' own words when one refused.
    static func report(_ offers: [Offer], _ outcome: Outcome, in window: NSWindow?,
                       center: CmuxToastCenter = .shared) {
        guard let window, !offers.isEmpty else { return }
        let names = AgentResumeStrings.list(offers.map(\.name))
        let toast: CmuxToast
        switch outcome {
        case .turnedOn:
            toast = CmuxToast(id: "agentResumeOffer.result", kind: "agentResumeOffer.on", message: AgentResumeStrings.on(names),
                              duration: .seconds(4), cause: .person)
        case .failed(let why):
            toast = CmuxToast(id: "agentResumeOffer.failed", kind: "agentResumeOffer.failed", message: AgentResumeStrings.failed(names),
                              detail: why, tone: .error, cause: .person)
        case .neverAgain, .later:
            return
        }
        _ = center.show(toast, in: window)
    }

    /// Adds `agent` to `sessions.agentResumeNeverAsk`, as the person's own choice.
    static func never(_ agent: String, in settings: SettingsController) async {
        let path = neverPath
        let current = settings.fileRoot.value(at: path)?.arrayValue?.compactMap(\.stringValue) ?? []
        let next = neverList(adding: agent, to: current)
        try? await settings.setSetting(at: path, to: .array(next.map(CmuxNextSettings.JSONValue.string)), by: .user)
    }
}

/// The offer's words (Resources/AgentResume.xcstrings). The agent's name is its own, never translated.
enum AgentResumeStrings {
    static func ask(_ name: String) -> String { text("agentResume.ask", "Turn on resume for %@?", name) }
    static func why(_ name: String) -> String {
        text("agentResume.why", "cmux adds %@’s hooks, so its session comes back after a crash or restart.", name)
    }
    static var whyMany: String {
        String(localized: "agentResume.whyMany", defaultValue: "cmux adds their hooks, so their sessions come back after a crash or restart.",
               table: "AgentResume", bundle: .localizedModule)
    }
    static var turnOn: String { String(localized: "agentResume.turnOn", defaultValue: "Turn On", table: "AgentResume", bundle: .localizedModule) }
    static func never(_ name: String) -> String { text("agentResume.never", "Never for %@", name) }
    static func on(_ name: String) -> String { text("agentResume.on", "Resume is on for %@", name) }
    static func failed(_ name: String) -> String { text("agentResume.failed", "Couldn’t turn on resume for %@", name) }

    /// Agent names as one phrase in the person's language: "OpenCode", "OpenCode and Pi", "Amp, OpenCode and Pi".
    static func list(_ names: [String]) -> String {
        ListFormatter.localizedString(byJoining: names)
    }

    private static func text(_ key: StaticString, _ english: String.LocalizationValue, _ name: String) -> String {
        String(format: String(localized: key, defaultValue: english, table: "AgentResume", bundle: .localizedModule), name)
    }
}
