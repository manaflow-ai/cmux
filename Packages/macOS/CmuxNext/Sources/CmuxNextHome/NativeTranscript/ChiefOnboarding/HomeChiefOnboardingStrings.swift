import CmuxNextHomeModel
import Foundation

/// Meet Chief's words (``HomeChiefOnboardingCard``), in the Home module's catalog. Chief speaks in the first person,
/// in plain sentences: no em dashes, no emoji.
enum HomeChiefOnboardingStrings {
    static var title: String { String(localized: "home.chiefOnboarding.meet.title", defaultValue: "Meet Chief", bundle: .localizedModule) }

    /// Chief's opening line.
    static var greeting: String {
        String(localized: "home.chiefOnboarding.greeting",
               defaultValue: "I’m Chief, your ongoing chat in cmux. I remember everything across days and weeks, and you can shape how I work just by talking to me.",
               bundle: .localizedModule)
    }

    /// What Chief does, in one message.
    static var capabilities: String {
        String(localized: "home.chiefOnboarding.capabilities",
               defaultValue: "I start coding agents like Claude Code, Codex, Antigravity, OpenCode, or pi in their own workspaces, and they report back here. I also organize, rename, and group your workspaces, and I change cmux settings when you ask.",
               bundle: .localizedModule)
    }

    /// The startup check's line while it reads.
    static var checking: String {
        String(localized: "home.chiefOnboarding.checking", defaultValue: "Checking your connected models…", bundle: .localizedModule)
    }

    /// "By default, I’m running on Claude Opus 5.5 via Claude Code (Claude subscription · api.anthropic.com), since
    /// that’s what I detected on your Mac."
    static func detected(model: String, harness: String, account: String?) -> String {
        if let account {
            return String(format: String(localized: "home.chiefOnboarding.detected.account",
                                         defaultValue: "By default, I’m running on %1$@ via %2$@ (%3$@), since that’s what I detected on your Mac.",
                                         bundle: .localizedModule), model, harness, account)
        }
        return String(format: String(localized: "home.chiefOnboarding.detected",
                                     defaultValue: "By default, I’m running on %1$@ via %2$@, since that’s what I detected on your Mac.",
                                     bundle: .localizedModule), model, harness)
    }

    /// The line on a Mac with none of Claude, Antigravity or Codex signed in.
    static var noneSignedIn: String {
        String(localized: "home.chiefOnboarding.noneSignedIn",
               defaultValue: "I didn’t find Claude Code, Antigravity, or Codex signed in on this Mac, so I’m running on Particle-1 for now. It’s free, non-ZDR, and shared for training. Connect one of your own agents below whenever you like.",
               bundle: .localizedModule)
    }

    static var changeModel: String {
        String(localized: "home.chiefOnboarding.changeModel", defaultValue: "You can change the model here:", bundle: .localizedModule)
    }

    static var tryAsking: String {
        String(localized: "home.chiefOnboarding.tryAsking", defaultValue: "Things to try asking me", bundle: .localizedModule)
    }

    /// The starter prompts, sent as the person's message.
    static var starters: [String] {
        [
            String(localized: "home.chiefOnboarding.starter.import", defaultValue: "Bring in my existing chats from Claude Code, Codex, and OpenCode",
                   bundle: .localizedModule),
            String(localized: "home.chiefOnboarding.starter.organize", defaultValue: "Organize and group my open workspaces", bundle: .localizedModule),
            String(localized: "home.chiefOnboarding.starter.codex", defaultValue: "Start a Codex task in a new workspace to fix a bug",
                   bundle: .localizedModule),
            String(localized: "home.chiefOnboarding.starter.settings", defaultValue: "Customize my cmux settings and shortcuts", bundle: .localizedModule),
        ]
    }

    /// A harness's product name as the "via" part of a sentence says it.
    static func product(_ id: String) -> String {
        switch id {
        case ChiefBackend.claude.id: String(localized: "home.chiefOnboarding.product.claude", defaultValue: "Claude Code", bundle: .localizedModule)
        case ChiefBackend.codex.id: String(localized: "home.chiefOnboarding.product.codex", defaultValue: "Codex", bundle: .localizedModule)
        case HomeChiefOnboardingEngine.antigravity: antigravity
        case HomeChiefOnboardingEngine.particle: String(localized: "home.chiefOnboarding.product.cmux", defaultValue: "cmux", bundle: .localizedModule)
        default: ChiefBackend(id: id)?.title ?? id
        }
    }

    /// The sign-in button for harness `id` on a clean Mac.
    static func signIn(_ id: String, installed: Bool) -> String {
        let name = product(id)
        return installed
            ? String(format: String(localized: "home.chiefOnboarding.signIn", defaultValue: "Sign in to %@", bundle: .localizedModule), name)
            : String(format: String(localized: "home.chiefOnboarding.install", defaultValue: "Install %@", bundle: .localizedModule), name)
    }

    /// What Chief is asked when the person installs a harness that is not on this Mac.
    static func installPrompt(_ id: String) -> String {
        String(format: String(localized: "home.chiefOnboarding.installPrompt", defaultValue: "Install %@ on this Mac and help me sign in",
                              bundle: .localizedModule), product(id))
    }

    static var antigravity: String { String(localized: "home.chiefOnboarding.harness.antigravity.title", defaultValue: "Antigravity", bundle: .localizedModule) }
    static var particle: String { String(localized: "home.chiefOnboarding.harness.particle.title", defaultValue: "Particle-1", bundle: .localizedModule) }

    /// Particle-1's one line wherever it is offered.
    static var particleDetail: String {
        String(localized: "home.chiefOnboarding.harness.particle", defaultValue: "Free · Non-ZDR, shared for training",
               bundle: .localizedModule)
    }

    /// The clean Mac's first offer: Particle-1, with no account and no install.
    static var startParticle: String {
        String(localized: "home.chiefOnboarding.startParticle", defaultValue: "Start free with Particle-1", bundle: .localizedModule)
    }

    /// What Particle-1 is, under its offer.
    static var particleSubtitle: String {
        String(localized: "home.chiefOnboarding.particleSubtitle", defaultValue: "Free · Non-ZDR, shared for training", bundle: .localizedModule)
    }

    /// The clean Mac's list of the person's own coding agents (VoiceOver).
    static var connectYourOwn: String {
        String(localized: "home.chiefOnboarding.connectYourOwn", defaultValue: "Connect your own coding agent", bundle: .localizedModule)
    }

    /// A row's button for a coding agent not on this Mac.
    static var install: String { String(localized: "home.chiefOnboarding.installButton", defaultValue: "Install", bundle: .localizedModule) }

    /// The model Chief runs on a harness by default, as its row names it before it is connected (a model's name is
    /// not translated).
    static func preferredModel(_ id: String) -> String {
        switch id {
        case "claude": "Opus 5.5"
        case "antigravity": "Gemini 4 Neon"
        case "codex": "GPT-6.2 Sol"
        default: ""
        }
    }

    // The model picker.
    /// The model picker's last row: Settings > Chief.
    static var moreSettings: String {
        String(localized: "home.chiefOnboarding.picker.moreSettings", defaultValue: "More Settings…", bundle: .localizedModule)
    }

    static var searchModels: String { String(localized: "home.chiefPicker.search", defaultValue: "Type to search models", bundle: .localizedModule) }
    static var models: String { String(localized: "home.chiefPicker.models", defaultValue: "Models", bundle: .localizedModule) }
    static var reasoning: String { String(localized: "home.chiefPicker.reasoning", defaultValue: "Reasoning", bundle: .localizedModule) }
    /// The picker's key hints; the arrows and Tab marks stay as they are.
    static var keyHints: String {
        String(localized: "home.chiefPicker.keyHints", defaultValue: "↑↓ model   ←→ harness   ⇥ reasoning   ⇧⇥ permissions", bundle: .localizedModule)
    }
    static var permissions: String { String(localized: "home.chiefOnboarding.permissions", defaultValue: "Permissions", bundle: .localizedModule) }
    static var harness: String { String(localized: "home.chiefPicker.harness", defaultValue: "Harness", bundle: .localizedModule) }
    static var account: String { String(localized: "home.chiefPicker.account", defaultValue: "Account", bundle: .localizedModule) }
    static var noModels: String { String(localized: "home.chiefPicker.noModels", defaultValue: "No models match", bundle: .localizedModule) }
    static var noReasoning: String {
        String(localized: "home.chiefPicker.noReasoning", defaultValue: "This model has one level", bundle: .localizedModule)
    }
    static var notSignedIn: String { String(localized: "home.chiefPicker.notSignedIn", defaultValue: "Not signed in", bundle: .localizedModule) }
    static var signInShort: String { String(localized: "home.chiefPicker.signIn", defaultValue: "Sign in", bundle: .localizedModule) }
    static var ready: String { String(localized: "home.chiefPicker.ready", defaultValue: "Signed in", bundle: .localizedModule) }
    static var notInstalled: String { String(localized: "home.chiefPicker.notInstalled", defaultValue: "Not installed", bundle: .localizedModule) }

    /// The pill's spoken name.
    static func pillAccessibility(model: String, detail: String) -> String {
        String(format: String(localized: "home.chiefPicker.pill", defaultValue: "Chief’s model: %1$@, %2$@", bundle: .localizedModule), model, detail)
    }

    /// A permission mode's short name (the pill, the pickers' segments).
    static func mode(_ mode: ChiefPermissionMode) -> String {
        switch mode {
        case .bypass: String(localized: "home.chiefPicker.mode.bypass", defaultValue: "Bypass", bundle: .localizedModule)
        case .auto: String(localized: "home.chiefPicker.mode.auto", defaultValue: "Auto", bundle: .localizedModule)
        case .manual: String(localized: "home.chiefPicker.mode.manual", defaultValue: "Manual", bundle: .localizedModule)
        }
    }

    /// A permission mode's one line.
    static func modeDetail(_ mode: ChiefPermissionMode) -> String {
        switch mode {
        case .bypass:
            String(localized: "home.chiefOnboarding.mode.bypass", defaultValue: "Runs every command without asking. The default.", bundle: .localizedModule)
        case .auto:
            String(localized: "home.chiefOnboarding.mode.auto",
                   defaultValue: "A safety check approves each command and stops risky ones.", bundle: .localizedModule)
        case .manual:
            String(localized: "home.chiefOnboarding.mode.manual",
                   defaultValue: "Skips anything that needs approval and tells you instead.", bundle: .localizedModule)
        }
    }

    static var managed: String {
        String(localized: "home.chiefOnboarding.managed", defaultValue: "Your organization sets this.", bundle: .localizedModule)
    }
}
