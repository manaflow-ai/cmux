public import CmuxNextDaemon
public import Foundation

// Apart from AgentResumeOffers.swift: CmuxNextDaemon and CmuxNextSettings both name a `JSONValue`.
extension AgentResumeOffers {
    /// The daemon event's name (cmux-tui spec/events.md `agent-resume-offer`).
    public static let eventName = "agent-resume-offer"

    /// The offer in a daemon event's payload; nil without an agent id.
    public nonisolated static func offer(from payload: JSONValue) -> Offer? {
        offer(agent: payload["agent"]?.stringValue, name: payload["name"]?.stringValue)
    }

    /// Takes every `agent-resume-offer` the daemon behind `store` sends (pushed; no polling). The
    /// store's subscription keeps these offers for the store's life: the composition root needs no
    /// other owner.
    public func follow(_ store: DaemonStore) {
        store.sideEvents.subscribe { event in
            guard case .unknown(name: Self.eventName, let payload) = event, let offer = Self.offer(from: payload) else { return }
            self.take(offer)
        }
    }

    /// Runs `agent hook install <agent>` with the bundled CLI at `cli`: nil when it succeeded, else
    /// its refusal (``SettingsAgentIntegrations/refusal(of:_:)``; empty when it did not answer).
    public static func install(_ agent: String, cli: URL?) async -> String? {
        await install(agent, cli: cli, run: SettingsAgentIntegrations.run)
    }

    /// ``install(_:cli:)`` with the process runner given (tests).
    static func install(_ agent: String, cli: URL?,
                        run: @concurrent @Sendable (URL, [String]) async throws -> (Int32, Data, Data)) async -> String? {
        guard let cli, let reply = try? await run(cli, ["--json", "agent", "hook", "install", agent]) else { return "" }
        switch SettingsAgentIntegrations.refusal(of: agent, reply) {
        case nil: return nil
        case .text(let text)?: return text
        case .kind?: return ""
        }
    }
}
