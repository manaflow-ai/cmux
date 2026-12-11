public import Foundation

/// The offer to turn on an agent CLI's hooks, so the agent resumes after a crash or restart: the
/// daemon's `agent-resume-offer` (cmux-tui-core mux/agent_resume_offer.rs) names an agent CLI that
/// just started in a terminal without cmux's hooks, and this asks the person once for it. The
/// three answers: Turn On runs `agent hook install <id>` (what Settings > Agents > Agent
/// integrations runs), Never adds the agent to `sessions.agentResumeNeverAsk`, and Not Now (the
/// close button) keeps nothing: the next start of that CLI asks again. One offer per agent shows at
/// a time; "Don't ask for any agent" is `sessions.askAgentResume`, which the daemon reads.
/// The App supplies the toast (``Present``) and the result notice (``Report``).
@MainActor
public final class AgentResumeOffers {
    /// One agent to ask about.
    public nonisolated struct Offer: Equatable, Sendable {
        /// The provider id `agent hook install` takes (`antigravity` for `agy`).
        public let agent: String
        /// The agent's own name, for the text.
        public let name: String

        public init(agent: String, name: String) {
            self.agent = agent
            self.name = name
        }
    }

    /// What the person chose.
    public nonisolated enum Answer: Equatable, Sendable { case turnOn, never, notNow }

    /// What an answer did, for the notice after it.
    public nonisolated enum Outcome: Equatable, Sendable {
        /// The hooks are on: the agent resumes from its next session.
        case turnedOn
        /// The install was refused, in the CLI's own words (or empty: no answer).
        case failed(String)
        /// This agent is never asked about again.
        case neverAgain
        /// Not now: nothing kept.
        case later
    }

    /// Shows `offer`; calls `answer` once with the person's choice.
    public typealias Present = @MainActor (_ offer: Offer, _ answer: @escaping @MainActor (Answer) -> Void) -> Void
    /// Says what an answer did (Turn On's result; nothing for Not Now).
    public typealias Report = @MainActor (_ offer: Offer, _ outcome: Outcome) -> Void

    /// The settings key Never writes.
    public static let neverPath = ["sessions", "agentResumeNeverAsk"]

    private let install: @MainActor (String) async -> String?
    private let never: @MainActor (String) async -> Void
    private let present: Present
    private let report: Report
    /// The agents whose offer shows now: one at a time per agent.
    private(set) var showing: Set<String> = []

    /// - Parameters:
    ///   - install: runs `agent hook install <id>`; nil when it succeeded, else the refusal's text.
    ///   - never: records "Never for this agent" (``neverList(adding:to:)`` into the settings file).
    public init(install: @escaping @MainActor (String) async -> String?, never: @escaping @MainActor (String) async -> Void,
                present: @escaping Present, report: @escaping Report) {
        self.install = install
        self.never = never
        self.present = present
        self.report = report
    }

    /// Takes one daemon offer: shows it unless one for the same agent shows already.
    public func take(_ offer: Offer) {
        guard showing.insert(offer.agent).inserted else { return }
        present(offer) { [weak self] answer in
            // task-owner: one answer's install or settings write; ends when it does.
            // main-hop-allow: not a frame's work: it awaits the `agent hook install` process or one
            // settings write; its main-actor work is one set removal and one notice, one time per
            // answer the person gives on the toast
            Task { @MainActor in await self?.answer(answer, for: offer) }
        }
    }

    /// Carries out `answer` for `offer`, then reports what it did.
    @discardableResult
    func answer(_ answer: Answer, for offer: Offer) async -> Outcome {
        // The agent stays taken until its install or settings write ends: a start of the same CLI
        // meanwhile asks nothing.
        defer { showing.remove(offer.agent) }
        let outcome: Outcome
        switch answer {
        case .notNow:
            outcome = .later
        case .never:
            await never(offer.agent)
            outcome = .neverAgain
        case .turnOn:
            outcome = await install(offer.agent).map(Outcome.failed) ?? .turnedOn
        }
        if outcome != .later { report(offer, outcome) }
        return outcome
    }

    /// The offer of an event's `agent` and `name` fields; nil without an agent id. A missing name
    /// shows the id.
    public nonisolated static func offer(agent: String?, name: String?) -> Offer? {
        guard let agent, !agent.isEmpty else { return nil }
        return Offer(agent: agent, name: name.flatMap { $0.isEmpty ? nil : $0 } ?? agent)
    }

    /// `sessions.agentResumeNeverAsk` with `agent` added once: the ids in `current` that are
    /// strings, in order, then `agent` when it is not one of them.
    public nonisolated static func neverList(adding agent: String, to current: [String]) -> [String] {
        current.contains(agent) ? current : current + [agent]
    }
}
