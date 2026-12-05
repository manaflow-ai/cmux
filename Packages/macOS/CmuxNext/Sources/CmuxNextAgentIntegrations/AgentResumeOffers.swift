public import Foundation

/// The offer to turn on an agent CLI's hooks, so the agent resumes after a crash or restart: the
/// daemon's `agent-resume-offer` (cmux-tui-core mux/agent_resume_offer.rs) names an agent CLI that
/// just started in a terminal without cmux's hooks, and this asks the person for it. The
/// three answers: Turn On runs `agent hook install <id>` (what Settings > Agents > Agent
/// integrations runs), Never adds the agent to `sessions.agentResumeNeverAsk`, and Not Now (the
/// close button) keeps nothing: the next start of that CLI asks again. "Don't ask for any agent" is
/// `sessions.askAgentResume`, which the daemon reads.
///
/// Offers that arrive while one shows join it: one question for all of them ("Turn on resume for
/// OpenCode and Pi?"), one answer for all, never a stack of toasts of one kind (Lawrence, 2026-12-04, on two
/// resume toasts piled over a terminal: "we need to redesign the toasts as well").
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

    /// Shows the question for `offers` (every offer waiting, oldest first), in place of the one showing; calls
    /// `answer` once with the person's choice. A question replaced by a bigger one answers nothing that counts.
    public typealias Present = @MainActor (_ offers: [Offer], _ answer: @escaping @MainActor (Answer) -> Void) -> Void
    /// Says what an answer did for `offers` (Turn On's result; nothing for Not Now).
    public typealias Report = @MainActor (_ offers: [Offer], _ outcome: Outcome) -> Void

    /// The settings key Never writes.
    public static let neverPath = ["sessions", "agentResumeNeverAsk"]

    private let install: @MainActor (String) async -> String?
    private let never: @MainActor (String) async -> Void
    private let present: Present
    private let report: Report
    /// The offers the question shows now, oldest first.
    private(set) var asking: [Offer] = []
    /// The agents whose answer runs now (an install, a settings write): a start meanwhile asks nothing.
    private(set) var answering: Set<String> = []
    /// Which question is current: a replaced question's answer is ignored.
    private var question = 0
    /// The agents asked about or being answered now: one offer per agent at a time.
    var showing: Set<String> { answering.union(asking.map(\.agent)) }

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

    /// Takes one daemon offer: it joins the question showing, unless its agent is asked about or answered already.
    public func take(_ offer: Offer) {
        guard !showing.contains(offer.agent) else { return }
        asking.append(offer)
        question += 1
        let asked = question
        present(asking) { [weak self] answer in
            guard let self, asked == self.question else { return }
            let offers = self.asking
            self.asking = []
            self.question += 1
            self.answering.formUnion(offers.map(\.agent))
            // task-owner: one answer's installs or settings writes; ends when they do.
            // main-hop-allow: not a frame's work: it awaits the `agent hook install` processes or the
            // settings writes; its main-actor work is a set removal and a notice, once per answer the
            // person gives on the toast
            Task { @MainActor in await self.answer(answer, for: offers) }
        }
    }

    /// Carries out `answer` for one offer, then reports what it did (tests).
    @discardableResult
    func answer(_ answer: Answer, for offer: Offer) async -> Outcome {
        asking.removeAll { $0.agent == offer.agent }
        answering.insert(offer.agent)
        return await self.answer(answer, for: [offer])
    }

    /// Carries out `answer` for every offer of one question, then reports what it did: one notice for the
    /// agents turned on, one for those whose install was refused (the CLIs' own words, a line each).
    @discardableResult
    func answer(_ answer: Answer, for offers: [Offer]) async -> Outcome {
        // The agents stay taken until their installs or settings writes end: a start of the same CLI
        // meanwhile asks nothing.
        defer { answering.subtract(offers.map(\.agent)) }
        switch answer {
        case .notNow:
            return .later
        case .never:
            for offer in offers { await never(offer.agent) }
            report(offers, .neverAgain)
            return .neverAgain
        case .turnOn:
            var on: [Offer] = [], refused: [(Offer, String)] = []
            for offer in offers {
                if let why = await install(offer.agent) { refused.append((offer, why)) } else { on.append(offer) }
            }
            if !on.isEmpty { report(on, .turnedOn) }
            guard !refused.isEmpty else { return .turnedOn }
            let words = refused.count == 1 ? refused[0].1
                : refused.map { $0.1.isEmpty ? $0.0.name : "\($0.0.name): \($0.1)" }.joined(separator: "\n")
            report(refused.map(\.0), .failed(words))
            return .failed(words)
        }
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
