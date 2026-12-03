import AppKit
import CmuxNextAgentIntegrations
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextSettings

/// The toast of ``AgentResumeOffers``: "Turn on resume for Antigravity?" when an agent CLI
/// without cmux's hooks starts in a terminal (the daemon's `agent-resume-offer`). Turn On installs
/// its hooks, Never for Antigravity stops asking about it, and closing it (or letting it time out)
/// is Not Now: the next start asks again. "Don't ask for any agent" is Settings > Agents
/// (`sessions.askAgentResume`), where the per-agent choices are too.
@MainActor
enum AgentResumeOfferToast {
    /// The offers of this app's local daemon, kept for the app's life.
    private static var offers: AgentResumeOffers?

    /// Follows the local daemon's offers. Once per app run.
    static func start(_ services: AppServices, settings: SettingsController) {
        guard offers == nil else { return }
        let window = { [weak services] in services?.windows.active?.window ?? NSApp.mainWindow }
        let made = AgentResumeOffers(
            install: { [bundled = services.bundledCLI] agent in await AgentResumeOffers.install(agent, cli: await bundled.resolve()) },
            never: { [weak settings] agent in if let settings { await never(agent, in: settings) } },
            present: { offer, answer in present(offer, in: window(), answer: answer) },
            report: { offer, outcome in report(offer, outcome, in: window()) })
        made.follow(services.daemon.store)
        offers = made
    }

    /// The offer as a toast: the question, why in its details, Turn On and Never for <name>.
    static func toast(_ offer: AgentResumeOffers.Offer) -> CmuxToast {
        CmuxToast(id: "agentResumeOffer.\(offer.agent)", kind: "agentResumeOffer", message: AgentResumeStrings.ask(offer.name),
                  detail: AgentResumeStrings.why(offer.name), action: CmuxToast.Action(title: AgentResumeStrings.turnOn),
                  secondaryAction: CmuxToast.Action(title: AgentResumeStrings.never(offer.name)),
                  duration: .seconds(20), cause: .background)
    }

    /// Shows `offer` in `window`; with none, it is Not Now (asked again at the next start).
    static func present(_ offer: AgentResumeOffers.Offer, in window: NSWindow?, center: CmuxToastCenter = .shared,
                        answer: @escaping @MainActor (AgentResumeOffers.Answer) -> Void) {
        guard let window else { return answer(.notNow) }
        let handle = center.show(toast(offer), in: window)
        handle.onAction = { answer(.turnOn) }
        handle.onSecondaryAction = { answer(.never) }
        // Closed, timed out or replaced: Not Now. A button already answered (reason `action`).
        handle.onDismiss = { reason in if reason != .action { answer(.notNow) } }
    }

    /// What Turn On did: a short notice, the CLI's own words when it refused.
    static func report(_ offer: AgentResumeOffers.Offer, _ outcome: AgentResumeOffers.Outcome, in window: NSWindow?,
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
        let path = AgentResumeOffers.neverPath
        let current = settings.fileRoot.value(at: path)?.arrayValue?.compactMap(\.stringValue) ?? []
        let next = AgentResumeOffers.neverList(adding: agent, to: current)
        try? await settings.setSetting(at: path, to: .array(next.map(CmuxNextSettings.JSONValue.string)), by: .user)
    }
}

/// The offer's words (AgentDialogs.xcstrings). The agent's name is its own, never translated.
enum AgentResumeStrings {
    static func ask(_ name: String) -> String { text("agentResume.ask", "Turn on resume for %@?", name) }
    static func why(_ name: String) -> String {
        text("agentResume.why", "cmux adds %@’s hooks, so its session comes back after a crash or restart.", name)
    }
    static var turnOn: String { String(localized: "agentResume.turnOn", defaultValue: "Turn On", table: "AgentDialogs", bundle: .module.inAppLanguage) }
    static func never(_ name: String) -> String { text("agentResume.never", "Never for %@", name) }
    static func on(_ name: String) -> String { text("agentResume.on", "Resume is on for %@", name) }
    static func failed(_ name: String) -> String { text("agentResume.failed", "Couldn’t turn on resume for %@", name) }

    private static func text(_ key: StaticString, _ english: String.LocalizationValue, _ name: String) -> String {
        String(format: String(localized: key, defaultValue: english, table: "AgentDialogs", bundle: .module.inAppLanguage), name)
    }
}
