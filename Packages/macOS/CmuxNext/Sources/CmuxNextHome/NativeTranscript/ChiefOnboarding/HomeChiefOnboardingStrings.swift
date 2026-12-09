import CmuxNextHomeModel
import Foundation

/// Meet Chief copy: clear, calm, honest, zero em dashes, zero emojis.
public struct HomeChiefOnboardingStrings {
    public init() {}
    public static let accessibilityTitle = "Meet Chief"

    /// Exact opening message from Chief.
    public static let introMessage =
        "I’m Chief, your ongoing chat in cmux. I remember everything across days and weeks, and you can shape how I work just by talking to me."

    public static let capabilitiesHeading = "Things I can do:"

    public static let capabilities: [String] = [
        "Start tasks with any coding agent (Claude, Codex, Antigravity, OpenCode, pi) in its own workspace so they report back here",
        "See, organize, rename, and group your workspaces",
        "Change cmux settings",
    ]

    public static let checkingModels = "Checking your connected models…"
    public static let finishingModelCheck = "Finishing model check…"

    public static let cleanMacStatement =
        "I didn’t find Claude Code, Antigravity, or Codex signed in on this Mac yet. Start right away with Particle-1 (Free), or connect your own coding agent:"

    public static let cleanMacParticleTitle = "Start free with Particle-1"
    public static let cleanMacParticleSubtitle = "Free · Ready right away · Non-ZDR, shared for training"
    public static let cleanMacConnectHeading = "Or connect your own agent"

    public static func cleanMacAgentTitle(_ id: String) -> String {
        switch id {
        case ChiefBackend.claude.id: "Claude Code"
        case HomeChiefOnboardingEngine.antigravity: "Antigravity"
        case ChiefBackend.codex.id: "Codex"
        default: harnessTitle(id)
        }
    }

    public static func cleanMacAgentModelNote(_ id: String) -> String {
        switch id {
        case ChiefBackend.claude.id: "Claude Opus 5.5"
        case HomeChiefOnboardingEngine.antigravity: "Gemini 4 Neon · Medium"
        case ChiefBackend.codex.id: "GPT-6.2 Sol · Medium"
        default: ""
        }
    }

    public static func cleanMacAgentSubtitle(_ id: String) -> String {
        switch id {
        case ChiefBackend.claude.id: "Uses your Claude subscription or API key"
        case HomeChiefOnboardingEngine.antigravity: "Uses your Google account"
        case ChiefBackend.codex.id: "Uses your OpenAI account or API key"
        default: ""
        }
    }

    public static func cleanMacActionTitle(for row: HomeChiefOnboardingEngine.HarnessRow) -> String {
        if row.availability.needsInstall { return install }
        switch row.id {
        case HomeChiefOnboardingEngine.antigravity: return "Sign in with Google"
        case ChiefBackend.codex.id: return "Sign in with OpenAI"
        default: return signIn
        }
    }

    public static let searchPlaceholder = "Type to search models"
    public static let reasoningHeading = "Reasoning"
    public static let reasoningUnavailable = "Fixed for this model"
    public static let noMatchingModels = "No matching models"

    public static let particleOfferTitle = "Particle-1"
    public static let particleFreeBadge = "Free"
    public static let particleFooterNote = "Free hosted inference · non-ZDR, shared for training"
    public static let particleOfferBody =
        "Try Chief right now with Particle-1, free hosted inference. Non-ZDR, shared for training."
    public static let useParticle = "Use Particle-1"
    public static let signInAndUseParticle = "Sign in and use Particle-1"

    public static let setUpModel = "Set up model"
    public static let signIn = "Sign in"
    public static let install = "Install"
    public static let moreSettings = "More Settings…"

    public static let statusReady = "Ready"
    public static let statusChecking = "Checking…"
    public static let statusNotSignedIn = "Not signed in"
    public static let statusExpired = "Sign-in expired"
    public static let statusNotInstalled = "Not installed"

    public static func harnessTitle(_ id: String) -> String {
        switch id {
        case ChiefBackend.claude.id: "Claude"
        case HomeChiefOnboardingEngine.antigravity: "Antigravity"
        case ChiefBackend.codex.id: "Codex"
        case HomeChiefOnboardingEngine.particle: "Particle-1"
        default: ChiefBackend(id: id)?.title ?? id.chiefHarnessName
        }
    }

    public static func availabilityLabel(_ availability: HomeChiefOnboardingEngine.Availability) -> String {
        switch availability {
        case .checking: statusChecking
        case .ready: statusReady
        case .notSignedIn: statusNotSignedIn
        case .expired: statusExpired
        case .notInstalled: statusNotInstalled
        }
    }

    /// Formats Chief's transparent auto-pick status line using the real resolved harness, model,
    /// credential source, and endpoint (never bare "Default", zero em dashes).
    public static func readyStatement(engine: HomeChiefOnboardingEngine) -> String {
        let harnessID = engine.harness ?? ChiefBackend.claude.id
        let harnessName = harnessTitle(harnessID)
        let model = cleanModelName(engine.resolvedModelTitle, harnessID: harnessID)
        let effort = engine.resolvedEffortTitle?.trimmingCharacters(in: .whitespacesAndNewlines)

        let modelClause: String
        if harnessID == HomeChiefOnboardingEngine.particle {
            modelClause = "Particle-1"
        } else if model.isEmpty || model.caseInsensitiveCompare("Default") == .orderedSame {
            modelClause = harnessName
        } else if model.localizedCaseInsensitiveContains(harnessName) {
            if let effort, !effort.isEmpty, shouldMentionEffort(effort, harnessID: harnessID, model: model) {
                modelClause = "\(model) (\(effort))"
            } else {
                modelClause = model
            }
        } else if let effort, !effort.isEmpty, shouldMentionEffort(effort, harnessID: harnessID, model: model) {
            modelClause = "\(harnessName) (\(model), \(effort))"
        } else {
            modelClause = "\(harnessName) (\(model))"
        }

        let viaPhrase = naturalViaClause(authSource: engine.authSource, endpoint: engine.endpoint)
        if harnessID == HomeChiefOnboardingEngine.particle {
            return "I’ll run on \(modelClause)\(viaPhrase). Free hosted inference, non-ZDR, shared for training. Just type whenever you’re ready."
        }
        return "I’ll run on \(modelClause)\(viaPhrase). Just type whenever you’re ready."
    }

    /// Primary model label & secondary effort detail for the compact resting Liquid Glass pill
    /// (`[Mark]  Gemini 4 Neon   High` / `[Mark]  Claude Opus 5.5   High` / `[Mark]  Particle-1   Free`).
    public static func pillParts(engine: HomeChiefOnboardingEngine) -> (primary: String, detail: String?) {
        guard let harnessID = engine.harness else {
            return engine.isChecking ? (checkingModels, nil) : (setUpModel, nil)
        }
        if harnessID == HomeChiefOnboardingEngine.particle {
            return (particleOfferTitle, particleFreeBadge)
        }
        let primary = cleanModelName(engine.resolvedModelTitle, harnessID: harnessID)
        let detail = engine.resolvedEffortTitle.flatMap { value -> String? in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !primary.localizedCaseInsensitiveContains(trimmed) else { return nil }
            return trimmed
        }
        return (primary, detail)
    }

    private static func shouldMentionEffort(_ effort: String, harnessID: String, model: String) -> Bool {
        if model.localizedCaseInsensitiveContains(effort) { return false }
        if harnessID == ChiefBackend.claude.id && effort.caseInsensitiveCompare("high") == .orderedSame {
            return false
        }
        return true
    }

    private static func cleanModelName(_ raw: String, harnessID: String) -> String {
        let trimmed = unwrapDefault(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.caseInsensitiveCompare("Default") == .orderedSame {
            return fallbackModelDisplay(for: harnessID)
        }
        return trimmed
    }

    private static func unwrapDefault(_ title: String) -> String {
        if title.hasPrefix("Default ("), title.hasSuffix(")") {
            let start = title.index(title.startIndex, offsetBy: 9)
            let end = title.index(before: title.endIndex)
            let inner = String(title[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !inner.isEmpty { return inner }
        }
        return title
    }

    private static func fallbackModelDisplay(for harnessID: String) -> String {
        switch harnessID {
        case ChiefBackend.claude.id: "Claude Opus 5.5"
        case HomeChiefOnboardingEngine.antigravity: "Gemini 4 Neon"
        case ChiefBackend.codex.id: "GPT-6.2 Sol"
        case HomeChiefOnboardingEngine.particle: "Particle-1"
        default: ""
        }
    }

    private static func naturalViaClause(authSource: String, endpoint: String) -> String {
        let source = authSource.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedSource: String
        switch source {
        case "Claude subscription (keychain)":
            normalizedSource = "your Claude subscription"
        case "Google account (agy)":
            normalizedSource = "your Google account"
        case "ChatGPT sign-in (~/.codex/auth.json)":
            normalizedSource = "your ChatGPT sign-in"
        case "Codex sign-in (keychain)", "Codex sign-in":
            normalizedSource = "your Codex sign-in"
        case "cmux account (Free, Non-ZDR)":
            normalizedSource = "your cmux account"
        default:
            if source.hasPrefix("Claude subscription (") {
                normalizedSource = "your Claude subscription"
            } else {
                normalizedSource = source
            }
        }
        if normalizedSource.isEmpty && host.isEmpty { return "" }
        if normalizedSource.isEmpty { return " (\(host))" }
        if host.isEmpty { return " via \(normalizedSource)" }
        return " via \(normalizedSource) (\(host))"
    }
}
