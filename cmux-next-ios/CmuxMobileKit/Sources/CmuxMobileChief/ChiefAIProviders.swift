import Foundation

/// Who receives what the person sends Chief, as the phone knows it from the Mac: Chief's engine
/// report (`chief.engine.get`, ``ChiefEngineReport``). App Review 5.1.2(i) asks the app to name the
/// third-party AI that gets personal data; ``ChiefAIConsent`` names these.
///
/// Chief runs on the person's Mac as an acpmux session of their own coding agent: `claude` by
/// default, Codex or another installed agent when they pick one. A memory-only
/// route can differ from the provider of image descriptions and reactions.
/// Include both in the services covered by the agreement.
///
/// Only a harness whose service is fixed by the agent itself is named: `claude` (the person's own
/// Claude Code login), `codex` and `gemini`. Every other harness (an endpoint the person added, such
/// as cmux models, a local model server, OpenCode, a team route) can send anywhere, and the phone
/// cannot see where, so the question says so generically instead of naming a wrong company.
public struct ChiefAIProviders: Equatable, Sendable {
    /// A company the question names.
    public enum Provider: String, CaseIterable, Sendable {
        case anthropic, openai, google

        /// "Anthropic (Claude)": the company, then the models people know it by.
        public var name: String {
            switch self {
            case .anthropic:
                String(localized: "mobile.chief.aiConsent.provider.anthropic", defaultValue: "Anthropic (Claude)", bundle: .module)
            case .openai:
                String(localized: "mobile.chief.aiConsent.provider.openai", defaultValue: "OpenAI (Codex)", bundle: .module)
            case .google:
                String(localized: "mobile.chief.aiConsent.provider.google", defaultValue: "Google (Gemini)", bundle: .module)
            }
        }
    }

    /// The companies to name, in the order Chief uses them (its turns first). Empty when
    /// ``isKnown`` is false: then nothing is named.
    public let named: [Provider]
    /// What an agreement covers (``ChiefAIConsent``): each named company's id when every one is
    /// named; else, as the question named no company, each harness as `harness:<id>` (`unknown`
    /// with no engine report at all). So a switch to another engine asks again, and an agreement
    /// to the general question never covers a company it did not name.
    public let keys: Set<String>

    /// Whether every service Chief sends to is named.
    public var isKnown: Bool { !named.isEmpty }

    /// Nobody known: no engine report from the Mac yet.
    public static let unknown = ChiefAIProviders(named: [], keys: ["unknown"])

    init(named: [Provider], keys: Set<String>) {
        self.named = named
        self.keys = keys
    }

    /// The services of `report`'s engine; ``unknown`` without one.
    public init(_ report: ChiefEngineReport?) {
        guard let engine = report?.engine, let turn = Self.harness(engine.harness) else {
            self.init(named: [], keys: Self.unknown.keys)
            return
        }
        // An older host omits its auxiliary provider. Preserve its previous
        // fallback and agreement keys rather than inventing a new recipient.
        let auxiliary = Self.harness(engine.auxiliaryHarness)
        let roles = [turn, Self.harness(engine.compactorHarness) ?? auxiliary ?? Self.claude]
            + [auxiliary, Self.harness(engine.classifierHarness)].compactMap { $0 }
        var named: [Provider] = []
        for harness in roles {
            guard let provider = Self.provider(of: harness) else {
                // One service the phone cannot name makes the whole question generic: naming only
                // the known ones would read as the full list. Its agreement covers these harnesses,
                // not their companies: a cmux models Chief also compacts on Claude, yet agreeing to
                // it must not let a later Claude Chief skip the question that names Anthropic.
                self.init(named: [], keys: Set(roles.map { "harness:" + $0 }))
                return
            }
            if !named.contains(provider) { named.append(provider) }
        }
        self.init(named: named, keys: Set(named.map(\.rawValue)))
    }

    /// The default harness: acpmux's Claude Code adapter on the person's own `claude` login
    /// (optchat-chief `host::DEFAULT_HARNESS`).
    static let claude = "claude"

    /// The company behind a harness whose agent fixes it; nil for any other harness.
    static func provider(of harness: String) -> Provider? {
        switch harness {
        case "claude": .anthropic
        case "codex": .openai
        case "gemini": .google
        default: nil
        }
    }

    private static func harness(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty, value != "default" else { return nil }
        return value
    }

    /// The named companies as a list in the person's language ("Anthropic (Claude) and OpenAI
    /// (Codex)"); nil when the question is generic.
    public var list: String? {
        guard isKnown else { return nil }
        return named.map(\.name).formatted(.list(type: .and))
    }
}
