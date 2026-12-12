public import AppKit
public import CmuxNextAgentIntegrations
import CmuxNextDesign
public import CmuxNextSettings

/// The toast of ``AgentResumeOffers``: "Install agent startup hook" when an agent CLI without
/// cmux's hooks starts in a terminal (the daemon's `agent-resume-offer`; Lawrence, 2026-12-02: "a
/// toast, asking them if they want to install agent startup hook ... no/never show again"). Install
/// adds its hooks, Never stops asking about that agent, and the close button (Not now) or a time
/// out keeps nothing: the next start asks again. "Don't ask for any agent" is Settings > Agents
/// (`sessions.askAgentResume`), where the per-agent choices are too.
extension AgentResumeOffers {
    /// Offers shown as toasts in `window()`; `cli` is the bundled CLI that runs
    /// `agent hook install`. Hand it the daemon's offers with ``follow(_:)``.
    public convenience init(toastsIn window: @escaping @MainActor () -> NSWindow?, settings: SettingsController,
                            cli: @escaping @MainActor () async -> URL?) {
        self.init(
            install: { agent in await Self.install(agent, cli: await cli()) },
            never: { [weak settings] agent in if let settings { await Self.never(agent, in: settings) } },
            present: { offer, answer in Self.present(offer, in: window(), answer: answer) },
            report: { offer, outcome in Self.report(offer, outcome, in: window()) })
    }

    /// The offer as a toast: the question, which agent and why in its details, Install, Never, and
    /// close as Not now.
    static func toast(_ offer: Offer) -> CmuxToast {
        CmuxToast(id: "agentResumeOffer.\(offer.agent)", kind: "agentResumeOffer", message: AgentResumeStrings.ask,
                  detail: AgentResumeStrings.why(offer.name), action: CmuxToast.Action(title: AgentResumeStrings.install),
                  secondaryAction: CmuxToast.Action(title: AgentResumeStrings.never),
                  duration: .seconds(20), cause: .background, closeTitle: AgentResumeStrings.notNow)
    }

    /// Shows `offer` in `window`; with none, it is Not Now (asked again at the next start).
    static func present(_ offer: Offer, in window: NSWindow?, center: CmuxToastCenter = .shared,
                        answer: @escaping @MainActor (Answer) -> Void) {
        guard let window else { return answer(.notNow) }
        let handle = center.show(toast(offer), in: window)
        handle.onAction = { answer(.turnOn) }
        handle.onSecondaryAction = { answer(.never) }
        // Closed, timed out or replaced: Not Now. A button already answered (reason `action`).
        handle.onDismiss = { reason in if reason != .action { answer(.notNow) } }
    }

    /// What Turn On did: a short notice, the CLI's own words when it refused.
    static func report(_ offer: Offer, _ outcome: Outcome, in window: NSWindow?,
                       center: CmuxToastCenter = .shared) {
        guard let window else { return }
        let toast: CmuxToast
        switch outcome {
        case .turnedOn:
            toast = CmuxToast(id: "agentResumeOffer.\(offer.agent).result", kind: "agentResumeOffer.on", message: AgentResumeStrings.on(offer.name),
                              duration: .seconds(4), cause: .person)
        case .failed(let why):
            toast = CmuxToast(id: "agentResumeOffer.\(offer.agent).result", kind: "agentResumeOffer.failed", message: AgentResumeStrings.failed(offer.name),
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
    static var ask: String { word("agentResume.ask", "Install agent startup hook") }
    static func why(_ name: String) -> String {
        text("agentResume.why", "%@ started without it. With the hook, cmux brings its session back after a crash or restart.", name)
    }
    static var install: String { word("agentResume.turnOn", "Install") }
    static var never: String { word("agentResume.never", "Never") }
    static var notNow: String { word("agentResume.notNow", "Not now") }
    static func on(_ name: String) -> String { text("agentResume.on", "Startup hook installed for %@", name) }
    static func failed(_ name: String) -> String { text("agentResume.failed", "Couldn’t install the startup hook for %@", name) }

    private static func word(_ key: StaticString, _ english: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: english, table: "AgentResume", bundle: .localizedModule)
    }

    private static func text(_ key: StaticString, _ english: String.LocalizationValue, _ name: String) -> String {
        String(format: String(localized: key, defaultValue: english, table: "AgentResume", bundle: .localizedModule), name)
    }
}
