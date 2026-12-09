import CmuxNextHomeModel
import Foundation

/// Meet Chief's words (``HomeChiefOnboardingRows``, the model pill and its picker), in the Home module's catalog.
/// Chief's messages speak in the first person, plainly: no dashes, no emoji.
enum HomeChiefOnboardingStrings {
    /// The view's name, for VoiceOver.
    static var title: String { String(localized: "home.chiefOnboarding.meet.title", defaultValue: "Meet Chief", bundle: .localizedModule) }

    // MARK: Chief's messages

    /// Two sentences as one paragraph of Chief's message. Each sentence is its own catalog entry (the UI text
    /// budget counts words per entry); a sentence that ends in a full-width stop takes no space after it.
    static func paragraph(_ first: String, _ second: String) -> String {
        guard let last = first.last else { return second }
        return "。！？".contains(last) ? first + second : first + " " + second
    }

    static var hello: String {
        paragraph(String(localized: "home.chiefOnboarding.hello.who", defaultValue: "I’m Chief, your ongoing chat in cmux.", bundle: .localizedModule),
                  String(localized: "home.chiefOnboarding.hello.memory",
                         defaultValue: "I remember everything across days and weeks, and you can shape how I work just by talking to me.",
                         bundle: .localizedModule))
    }
    static var about: String {
        paragraph(String(localized: "home.chiefOnboarding.about.agents",
                         defaultValue: "I start coding agents like Claude Code, Codex, Antigravity, OpenCode, or pi in their own workspaces, and they report back here.",
                         bundle: .localizedModule),
                  String(localized: "home.chiefOnboarding.about.workspaces",
                         defaultValue: "I also organize, rename, and group your workspaces, and change cmux settings.", bundle: .localizedModule))
    }
    static var checking: String {
        String(localized: "home.chiefOnboarding.checking", defaultValue: "Checking your connected models…", bundle: .localizedModule)
    }

    /// "By default, I’m running on Claude Opus 5.5 via Claude Code (Claude subscription · api.anthropic.com), since
    /// that’s what I detected on your Mac."
    static func defaultLine(model: String, harness: String, receipt: String?) -> String {
        guard let receipt else {
            return String(format: String(localized: "home.chiefOnboarding.detected.plain",
                                         defaultValue: "By default, I’m running on %1$@ via %2$@, since that’s what I detected on your Mac.",
                                         bundle: .localizedModule), model, harness)
        }
        return String(format: String(localized: "home.chiefOnboarding.detected",
                                     defaultValue: "By default, I’m running on %1$@ via %2$@ (%3$@), since that’s what I detected on your Mac.",
                                     bundle: .localizedModule), model, harness, receipt)
    }

    /// The same line after the person picked another harness or model.
    static func changedLine(model: String, harness: String, receipt: String?) -> String {
        guard let receipt else {
            return String(format: String(localized: "home.chiefOnboarding.changedLine.plain", defaultValue: "I’m now running on %1$@ via %2$@.",
                                         bundle: .localizedModule), model, harness)
        }
        return String(format: String(localized: "home.chiefOnboarding.changedLine", defaultValue: "I’m now running on %1$@ via %2$@ (%3$@).",
                                     bundle: .localizedModule), model, harness, receipt)
    }

    /// The same line for Particle-1, which is its own harness and model.
    static func particleLine(receipt: String?) -> String {
        guard let receipt else {
            return String(localized: "home.chiefOnboarding.particleLine.plain", defaultValue: "I’m now running on Particle-1.", bundle: .localizedModule)
        }
        return String(format: String(localized: "home.chiefOnboarding.particleLine", defaultValue: "I’m now running on Particle-1 (%@).",
                                     bundle: .localizedModule), receipt)
    }

    /// A Mac with none of Claude, Antigravity and Codex signed in: Chief's line over the Particle-1 option and the
    /// three agents' rows.
    static var cleanLine: String {
        paragraph(String(localized: "home.chiefOnboarding.clean.notFound",
                         defaultValue: "I didn’t find Claude Code, Antigravity, or Codex signed in on this Mac yet.", bundle: .localizedModule),
                  String(localized: "home.chiefOnboarding.clean.start",
                         defaultValue: "Start right away with Particle-1 (Free), or connect your own coding agent:", bundle: .localizedModule))
    }
    static var changeHere: String {
        String(localized: "home.chiefOnboarding.changeHere", defaultValue: "You can change the model here:", bundle: .localizedModule)
    }
    static var tryAsking: String {
        String(localized: "home.chiefOnboarding.tryAsking", defaultValue: "Things to try asking me", bundle: .localizedModule)
    }
    /// The starter prompts under Chief's messages; a click sends one.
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

    // MARK: Harnesses

    /// The harness as Chief and the picker name it.
    static func harnessName(_ id: String) -> String {
        switch id {
        case ChiefBackend.claude.id: String(localized: "home.chiefOnboarding.harness.claude.title", defaultValue: "Claude Code", bundle: .localizedModule)
        case ChiefBackend.codex.id: String(localized: "home.chiefOnboarding.harness.codex.title", defaultValue: "Codex", bundle: .localizedModule)
        case HomeChiefOnboardingEngine.antigravity:
            String(localized: "home.chiefOnboarding.harness.antigravity.title", defaultValue: "Antigravity", bundle: .localizedModule)
        case HomeChiefOnboardingEngine.particle:
            String(localized: "home.chiefOnboarding.harness.particle.title", defaultValue: "Particle-1", bundle: .localizedModule)
        default: ChiefBackend(id: id)?.title ?? id
        }
    }
    /// The Particle-1 option on a Mac with nothing connected, and the line under it.
    static var startParticle: String {
        String(localized: "home.chiefOnboarding.particle.start", defaultValue: "Start free with Particle-1", bundle: .localizedModule)
    }
    static var particleSubtitle: String {
        String(localized: "home.chiefOnboarding.particle.subtitle", defaultValue: "Free · Non-ZDR, shared for training",
               bundle: .localizedModule)
    }
    /// VoiceOver's name for the list of the person's own agents under it.
    static var connectYourOwn: String {
        String(localized: "home.chiefOnboarding.connectYourOwn", defaultValue: "Connect your own coding agent", bundle: .localizedModule)
    }
    /// The model Chief runs on a harness by default, as its row names it before the harness is connected (the
    /// startup check's own preference; a model's name is not translated).
    static func preferredModel(_ harness: String) -> String {
        switch harness {
        case ChiefBackend.claude.id: "Opus 5.5"
        case HomeChiefOnboardingEngine.antigravity: "Gemini 4 Neon Medium"
        case ChiefBackend.codex.id: "GPT-6.2 Sol Medium"
        default: ""
        }
    }
    static var defaultModel: String { String(localized: "home.chiefOnboarding.defaultModel", defaultValue: "Default", bundle: .localizedModule) }

    /// One word for what the startup check found.
    static func status(_ status: HomeChiefOnboardingSetup.Connection.Status?) -> String {
        switch status {
        case .ready: String(localized: "home.chiefOnboarding.status.ready", defaultValue: "Connected", bundle: .localizedModule)
        case .signedOut: String(localized: "home.chiefOnboarding.status.signedOut", defaultValue: "Sign in", bundle: .localizedModule)
        case .expired: String(localized: "home.chiefOnboarding.status.expired", defaultValue: "Sign in again", bundle: .localizedModule)
        case .missing: String(localized: "home.chiefOnboarding.status.missing", defaultValue: "Install", bundle: .localizedModule)
        case nil: ""
        }
    }

    /// "Sign in to Codex", "Install Antigravity".
    static func connect(_ harness: String, status: HomeChiefOnboardingSetup.Connection.Status?) -> String {
        let format = status == .missing
            ? String(localized: "home.chiefOnboarding.connect.install", defaultValue: "Install %@", bundle: .localizedModule)
            : String(localized: "home.chiefOnboarding.connect.signIn", defaultValue: "Sign in to %@", bundle: .localizedModule)
        return String(format: format, harness)
    }

    // MARK: The model pill and its picker

    /// VoiceOver's name for the pill: "Model: Claude Opus 5.5, High, Bypass".
    static func pill(model: String, detail: String) -> String {
        String(format: String(localized: "home.chiefOnboarding.pill", defaultValue: "Model: %1$@, %2$@", bundle: .localizedModule), model, detail)
    }
    static var harness: String { String(localized: "home.chiefOnboarding.harness", defaultValue: "Harness", bundle: .localizedModule) }
    static var model: String { String(localized: "home.chiefOnboarding.model", defaultValue: "Model", bundle: .localizedModule) }
    static var effort: String { String(localized: "home.chiefOnboarding.effort", defaultValue: "Effort", bundle: .localizedModule) }
    static var reasoning: String { String(localized: "home.chiefOnboarding.reasoning", defaultValue: "Reasoning", bundle: .localizedModule) }
    static var permissions: String { String(localized: "home.chiefOnboarding.permissions", defaultValue: "Permissions", bundle: .localizedModule) }
    static var account: String { String(localized: "home.chiefOnboarding.account", defaultValue: "Account", bundle: .localizedModule) }
    static var moreSettings: String {
        String(localized: "home.chiefOnboarding.moreSettings", defaultValue: "More Settings…", bundle: .localizedModule)
    }
    static var search: String { String(localized: "home.chiefOnboarding.search", defaultValue: "Search models", bundle: .localizedModule) }
    static func noMatch(_ query: String) -> String {
        String(format: String(localized: "home.chiefOnboarding.noMatch", defaultValue: "No model matches “%@”", bundle: .localizedModule), query)
    }
    static var noEffort: String {
        String(localized: "home.chiefOnboarding.noEffort", defaultValue: "This model sets its own", bundle: .localizedModule)
    }
    static var notChecked: String {
        String(localized: "home.chiefOnboarding.notChecked", defaultValue: "Connection not checked yet", bundle: .localizedModule)
    }

    /// The mode's short name on the pill and in the picker.
    static func modeName(_ mode: ChiefPermissionMode) -> String {
        switch mode {
        case .bypass: String(localized: "home.chiefOnboarding.mode.bypass.name", defaultValue: "Bypass", bundle: .localizedModule)
        case .auto: String(localized: "home.chiefOnboarding.mode.auto.name", defaultValue: "Auto", bundle: .localizedModule)
        case .manual: String(localized: "home.chiefOnboarding.mode.manual.name", defaultValue: "Manual", bundle: .localizedModule)
        }
    }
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

    // MARK: Setup failures

    /// One plain sentence for a failure; `name` is the agent's name.
    static func failure(_ kind: HomeChiefSetupFailure.Kind, name: String) -> String {
        let format: String
        switch kind {
        case .notFound:
            format = String(localized: "home.chiefOnboarding.failure.notFound", defaultValue: "%@ is not installed on this Mac.", bundle: .localizedModule)
        case .signedOut:
            format = String(localized: "home.chiefOnboarding.failure.signedOut", defaultValue: "%@ is installed but not signed in.", bundle: .localizedModule)
        case .expired:
            format = String(localized: "home.chiefOnboarding.failure.expired", defaultValue: "The sign-in of %@ expired.", bundle: .localizedModule)
        case .providerUnreachable:
            format = String(localized: "home.chiefOnboarding.failure.providerUnreachable",
                            defaultValue: "%@ could not reach its service. This Mac may be offline, or a proxy may block the connection.",
                            bundle: .localizedModule)
        case .versionCheckFailed:
            format = String(localized: "home.chiefOnboarding.failure.versionCheckFailed", defaultValue: "%@ did not answer its version check.",
                            bundle: .localizedModule)
        case .tooOld:
            format = String(localized: "home.chiefOnboarding.failure.tooOld", defaultValue: "%@ is too old for cmux.", bundle: .localizedModule)
        case .modelsUnavailable:
            format = String(localized: "home.chiefOnboarding.failure.modelsUnavailable", defaultValue: "%@ returned no models.", bundle: .localizedModule)
        case .usageLimit:
            format = String(localized: "home.chiefOnboarding.failure.usageLimit", defaultValue: "%@ reached its usage limit.", bundle: .localizedModule)
        case .rateLimited:
            format = String(localized: "home.chiefOnboarding.failure.rateLimited", defaultValue: "%@ is rate limited right now.", bundle: .localizedModule)
        case .startTimedOut:
            format = String(localized: "home.chiefOnboarding.failure.startTimedOut", defaultValue: "%@ did not start in time.", bundle: .localizedModule)
        case .daemonUnreachable:
            return String(localized: "home.chiefOnboarding.failure.daemonUnreachable", defaultValue: "cmux could not reach its background service.",
                          bundle: .localizedModule)
        case .checkTimedOut:
            return String(localized: "home.chiefOnboarding.failure.checkTimedOut", defaultValue: "The startup check did not finish in time.",
                          bundle: .localizedModule)
        case .checkFailed:
            return String(localized: "home.chiefOnboarding.failure.checkFailed", defaultValue: "The startup check failed.", bundle: .localizedModule)
        }
        return String(format: format, name)
    }
    static var copyFixPrompt: String {
        String(localized: "home.chiefOnboarding.failure.copyPrompt", defaultValue: "Copy Fix Prompt", bundle: .localizedModule)
    }
    static var copied: String { String(localized: "home.chiefOnboarding.failure.copied", defaultValue: "Copied", bundle: .localizedModule) }
    static var retry: String { String(localized: "home.chiefOnboarding.failure.retry", defaultValue: "Retry", bundle: .localizedModule) }
    static var retrying: String {
        String(localized: "home.chiefOnboarding.failure.retrying", defaultValue: "Checking…", bundle: .localizedModule)
    }

    // MARK: The DEV bar (tagged dev builds only; not translated)

    static let devTag = "DEV"
    static let devPicker = "Picker"
    static let devSimulate = "Simulate"
    static func devSimulation(_ simulation: HomeChiefOnboardingSimulation) -> String {
        switch simulation {
        case .live: "Live"
        case .checking: "Checking…"
        case .claude: "Claude ready"
        case .antigravity: "Antigravity only"
        case .codex: "Codex only"
        case .cleanMissing: "Clean Mac (no CLI on PATH)"
        case .cleanSignedOut: "Clean Mac (signed out)"
        case .authExpired: "Fail: sign-in expired"
        case .oldVersion: "Fail: CLI too old"
        case .daemonRefused: "Fail: daemon socket refused"
        case .offline: "Fail: offline or proxy blocked"
        case .usageLimit: "Fail: usage limit reached"
        case .rateLimited: "Fail: rate limited"
        case .noModels: "Fail: model list empty"
        case .startTimeout: "Fail: session start timeout"
        }
    }
    static func devStyle(_ style: HomeChiefPickerStyle) -> String {
        switch style {
        case .concentric: "Concentric Pill-Morph Panel"
        case .menu: "Native Menu + Glass Dock"
        case .split: "Split Utility Sheet"
        case .lens: "Quiet Progressive Lens"
        }
    }
}
