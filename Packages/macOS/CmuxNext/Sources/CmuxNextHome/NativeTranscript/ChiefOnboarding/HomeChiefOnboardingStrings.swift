import CmuxNextHomeModel
import Foundation

/// Meet Chief's words (``HomeChiefOnboardingCard``), in the Home module's catalog. Chief's messages speak in the
/// first person, as the onboarding lab writes them.
enum HomeChiefOnboardingStrings {
    static func progress(_ step: Int, of count: Int) -> String {
        String(format: String(localized: "home.chiefOnboarding.progress", defaultValue: "Step %1$d of %2$d", bundle: .localizedModule), step, count)
    }
    static var skip: String { String(localized: "home.chiefOnboarding.skip", defaultValue: "Skip", bundle: .localizedModule) }
    static var back: String { String(localized: "home.chiefOnboarding.back", defaultValue: "Back", bundle: .localizedModule) }
    static var next: String { String(localized: "home.chiefOnboarding.next", defaultValue: "Continue", bundle: .localizedModule) }
    static var start: String { String(localized: "home.chiefOnboarding.start", defaultValue: "Start chatting", bundle: .localizedModule) }

    /// The step's name, for VoiceOver (the chat shows no title).
    static func title(_ step: ChiefOnboardingStep) -> String {
        switch step {
        case .meet: String(localized: "home.chiefOnboarding.meet.title", defaultValue: "Meet Chief", bundle: .localizedModule)
        case .harness: String(localized: "home.chiefOnboarding.harness.title", defaultValue: "Choose a harness", bundle: .localizedModule)
        case .customize: String(localized: "home.chiefOnboarding.customize.title", defaultValue: "Customize your Chief", bundle: .localizedModule)
        }
    }

    /// Chief's message at the top of the step.
    static func message(_ step: ChiefOnboardingStep) -> String {
        switch step {
        case .meet:
            String(localized: "home.chiefOnboarding.meet.message",
                   defaultValue: "Hey, I’m Chief, your assistant in cmux. Tell me what you want done, in plain words. I work only for you.",
                   bundle: .localizedModule)
        case .harness:
            String(localized: "home.chiefOnboarding.harness.message",
                   defaultValue: "Choose a harness and model to power my turns. You can switch any time.", bundle: .localizedModule)
        case .customize:
            String(localized: "home.chiefOnboarding.customize.message",
                   defaultValue: "Last step: customize your Chief. Pick a name, photo and permissions.", bundle: .localizedModule)
        }
    }

    /// Chief's second message on the step: what to reply with, so a typed answer works as well as a click.
    static func ask(_ step: ChiefOnboardingStep) -> String {
        switch step {
        case .meet:
            String(localized: "home.chiefOnboarding.meet.ask", defaultValue: "Ready to set me up? Reply here, or tap Continue.",
                   bundle: .localizedModule)
        case .harness:
            String(localized: "home.chiefOnboarding.harness.ask", defaultValue: "Which one should I run on? Reply with its name, or tap a card.",
                   bundle: .localizedModule)
        case .customize:
            String(localized: "home.chiefOnboarding.customize.ask", defaultValue: "What should I call myself? Reply with a name.",
                   bundle: .localizedModule)
        }
    }

    /// The person's answer that a click on Continue sends on the meet step.
    static var meetReply: String {
        String(localized: "home.chiefOnboarding.meet.reply", defaultValue: "Sounds good, let’s pick a harness.", bundle: .localizedModule)
    }

    /// The person's answer that a click on Continue sends on the harness step: the harness, its model and routing.
    static func harnessReply(harness: String, model: String, autoRoute: Bool) -> String {
        autoRoute
            ? String(format: String(localized: "home.chiefOnboarding.harness.replyRouted", defaultValue: "Use %1$@ (%2$@) with auto-routing.",
                                    bundle: .localizedModule), harness, model)
            : String(format: String(localized: "home.chiefOnboarding.harness.reply", defaultValue: "Use %1$@ (%2$@).", bundle: .localizedModule),
                     harness, model)
    }

    /// A typed answer on the harness step that names no harness.
    static var harnessUnknown: String {
        String(localized: "home.chiefOnboarding.harness.unknown",
               defaultValue: "Reply with Claude, Codex, Antigravity or OpenCode, or tap a card below.", bundle: .localizedModule)
    }

    // What Chief does (the first step).
    static var agentsTitle: String { String(localized: "home.chiefOnboarding.agents.title", defaultValue: "Runs agents for you", bundle: .localizedModule) }
    static var agentsDetail: String {
        String(localized: "home.chiefOnboarding.agents.detail",
               defaultValue: "Bigger jobs go to coding agents, each in its own workspace you can watch and join.", bundle: .localizedModule)
    }
    static var memoryTitle: String { String(localized: "home.chiefOnboarding.memory.title", defaultValue: "Remembers what matters", bundle: .localizedModule) }
    static var memoryDetail: String {
        String(localized: "home.chiefOnboarding.memory.line",
               defaultValue: "Your preferences, projects and decisions. See and edit what it keeps any time.", bundle: .localizedModule)
    }
    static var followUpTitle: String { String(localized: "home.chiefOnboarding.followUp.title", defaultValue: "Follows up", bundle: .localizedModule) }
    static var followUpDetail: String {
        String(localized: "home.chiefOnboarding.followUp.line",
               defaultValue: "Checks on agents, builds and PRs, and messages you here when something needs you.", bundle: .localizedModule)
    }

    // The harness step.
    /// One line under a harness card's name; nil for a harness with none.
    static func harnessDetail(_ id: String) -> String? {
        switch id {
        case ChiefBackend.claude.id:
            String(localized: "home.chiefOnboarding.harness.claude", defaultValue: "Claude Code, MCP tools, steers mid-turn.", bundle: .localizedModule)
        case HomeChiefOnboardingEngine.antigravity:
            String(localized: "home.chiefOnboarding.harness.antigravity", defaultValue: "Runs on this Mac with your Google account.",
                   bundle: .localizedModule)
        case HomeChiefOnboardingEngine.opencode:
            String(localized: "home.chiefOnboarding.harness.opencode", defaultValue: "Runs on this Mac with your OpenCode key.",
                   bundle: .localizedModule)
        case ChiefBackend.muse.id:
            String(localized: "home.chiefOnboarding.harness.muse", defaultValue: "Runs on this Mac with your Muse sign-in.", bundle: .localizedModule)
        case ChiefBackend.unii.id:
            String(localized: "home.chiefOnboarding.harness.unii", defaultValue: "Runs on your UniiChat account.", bundle: .localizedModule)
        default: ChiefBackend(id: id)?.hint
        }
    }
    static var antigravity: String { String(localized: "home.chiefOnboarding.harness.antigravity.title", defaultValue: "Antigravity", bundle: .localizedModule) }
    static var opencode: String { String(localized: "home.chiefOnboarding.harness.opencode.title", defaultValue: "OpenCode", bundle: .localizedModule) }
    // The harness step's setup (outputs/2026-12-09-chief-onboarding-harnesses, A Tiles).
    /// Chief's line on the harness step while no offered harness is signed in on this Mac.
    static var harnessNoneReady: String {
        String(localized: "home.chiefOnboarding.harness.noneReady",
               defaultValue: "I run on a coding agent, and none is signed in on this Mac yet. Pick one: I install it, then you sign in with your account.",
               bundle: .localizedModule)
    }
    /// A harness card's state, at its trailing edge.
    static var stateReady: String { String(localized: "home.chiefOnboarding.setup.ready", defaultValue: "Ready", bundle: .localizedModule) }
    static var stateSignIn: String { String(localized: "home.chiefOnboarding.setup.signIn", defaultValue: "Sign in", bundle: .localizedModule) }
    static var stateSetUp: String { String(localized: "home.chiefOnboarding.setup.setUp", defaultValue: "Set up", bundle: .localizedModule) }
    static var stateInstalling: String { String(localized: "home.chiefOnboarding.setup.installing", defaultValue: "Installing", bundle: .localizedModule) }
    static var stateSigningIn: String { String(localized: "home.chiefOnboarding.setup.signingIn", defaultValue: "Signing in", bundle: .localizedModule) }
    /// A harness card's line for its setup.
    static func setupLine(_ setup: HomeChiefOnboardingEngine.Setup) -> String {
        switch setup.state {
        case .ready:
            setup.label.map { String(format: String(localized: "home.chiefOnboarding.setup.signedInAs", defaultValue: "Signed in as %@.",
                                                    bundle: .localizedModule), $0) }
                ?? String(localized: "home.chiefOnboarding.setup.signedIn", defaultValue: "Signed in on this Mac.", bundle: .localizedModule)
        case .signInRequired:
            String(localized: "home.chiefOnboarding.setup.notSignedIn", defaultValue: "Installed. Not signed in yet.", bundle: .localizedModule)
        case .notInstalled:
            String(localized: "home.chiefOnboarding.setup.notInstalled", defaultValue: "Not on this Mac yet.", bundle: .localizedModule)
        }
    }
    /// The CLI a harness installs ("Claude Code").
    static func product(_ id: String) -> String {
        switch id {
        case ChiefBackend.claude.id: "Claude Code" // l10n-allow: a product name, never translated
        case ChiefBackend.codex.id: ChiefBackend.codex.title
        case HomeChiefOnboardingEngine.antigravity: antigravity
        case HomeChiefOnboardingEngine.opencode: opencode
        default: id
        }
    }
    static func installTitle(_ product: String) -> String {
        String(format: String(localized: "home.chiefOnboarding.setup.install.title", defaultValue: "Install %@", bundle: .localizedModule), product)
    }
    static func installingTitle(_ product: String) -> String {
        String(format: String(localized: "home.chiefOnboarding.setup.installing.title", defaultValue: "Installing %@", bundle: .localizedModule), product)
    }
    static func installedTitle(_ product: String) -> String {
        String(format: String(localized: "home.chiefOnboarding.setup.installed.title", defaultValue: "%@ is installed", bundle: .localizedModule), product)
    }
    static var installDetail: String {
        String(localized: "home.chiefOnboarding.setup.install.detail", defaultValue: "cmux runs its official installer.", bundle: .localizedModule)
    }
    static var install: String { String(localized: "home.chiefOnboarding.setup.install", defaultValue: "Install", bundle: .localizedModule) }
    // retry-prompt-ok: runs the installer again, which installs software on this Mac: the person chooses
    static var tryAgain: String { String(localized: "home.chiefOnboarding.setup.tryAgain", defaultValue: "Try again", bundle: .localizedModule) }
    static var cancel: String { String(localized: "home.chiefOnboarding.setup.cancel", defaultValue: "Cancel", bundle: .localizedModule) }
    static func signInTitle(_ harness: String) -> String {
        String(format: String(localized: "home.chiefOnboarding.setup.signIn.title", defaultValue: "Sign in to %@", bundle: .localizedModule), harness)
    }
    /// The sign-in row's line before the install is done.
    static var signInNext: String {
        String(localized: "home.chiefOnboarding.setup.signIn.next", defaultValue: "Next, you sign in with your account. It stays on this Mac.",
               bundle: .localizedModule)
    }
    /// The way tabs.
    static func wayTitle(_ way: String) -> String {
        switch way {
        case "device": String(localized: "home.chiefOnboarding.setup.way.device", defaultValue: "Device code", bundle: .localizedModule)
        case "key": String(localized: "home.chiefOnboarding.setup.way.key", defaultValue: "API key", bundle: .localizedModule)
        default: String(localized: "home.chiefOnboarding.setup.way.browser", defaultValue: "Browser", bundle: .localizedModule)
        }
    }
    /// The grey line under the ways, for `way` on harness `id`, while nothing runs.
    static func wayHelp(_ way: String, harness id: String) -> String {
        switch way {
        case "device":
            String(localized: "home.chiefOnboarding.setup.help.device", defaultValue: "Shows a code to enter on the ChatGPT page.", bundle: .localizedModule)
        // Only OpenCode signs in with a key here (HomeChiefOnboardingChief.ways).
        case "key":
            String(localized: "home.chiefOnboarding.setup.help.opencodeKey", defaultValue: "Paste a key from your OpenCode account.",
                   bundle: .localizedModule)
        default:
            String(localized: "home.chiefOnboarding.setup.help.browser", defaultValue: "Opens sign-in in your browser.", bundle: .localizedModule)
        }
    }
    /// The grey line while a sign-in waits: the device code to type, else the browser's approve.
    static func waitHelp(code: String?) -> String {
        if let code {
            return String(format: String(localized: "home.chiefOnboarding.setup.wait.code", defaultValue: "Enter %@ on the page that opened.",
                                         bundle: .localizedModule), code)
        }
        return String(localized: "home.chiefOnboarding.setup.wait.browser", defaultValue: "Approve on the page that opened in your browser.",
                      bundle: .localizedModule)
    }
    /// The sign-in row's button for `way` on harness `id`.
    static func signInButton(_ way: String, harness id: String) -> String {
        switch way {
        case "device": return String(localized: "home.chiefOnboarding.setup.button.code", defaultValue: "Get a code", bundle: .localizedModule)
        case "key": return String(localized: "home.chiefOnboarding.setup.button.key", defaultValue: "Save key", bundle: .localizedModule)
        default:
            let account = switch id {
            case ChiefBackend.codex.id: "ChatGPT" // l10n-allow: a brand name, never translated
            case HomeChiefOnboardingEngine.antigravity: "Google" // l10n-allow: a brand name, never translated
            default: ChiefBackend.claude.title
            }
            return String(format: String(localized: "home.chiefOnboarding.setup.button.browser", defaultValue: "Sign in with %@", bundle: .localizedModule),
                          account)
        }
    }
    /// The grey line while a sign-in waits for the code its page shows (Claude, Antigravity); `wrong`, after a code
    /// that did not work.
    static func codeHelp(wrong: Bool) -> String {
        wrong ? String(localized: "home.chiefOnboarding.setup.code.wrong", defaultValue: "That code did not work. Copy it again from the page.",
                       bundle: .localizedModule)
            : String(localized: "home.chiefOnboarding.setup.code.help", defaultValue: "Sign in on the page that opened, then paste the code it shows.",
                     bundle: .localizedModule)
    }
    /// The link to OpenCode's key page.
    static var getKey: String { String(localized: "home.chiefOnboarding.setup.getKey", defaultValue: "Get a key", bundle: .localizedModule) }
    static var codePlaceholder: String {
        String(localized: "home.chiefOnboarding.setup.code.placeholder", defaultValue: "Paste the code", bundle: .localizedModule)
    }
    static var keyPlaceholder: String {
        String(localized: "home.chiefOnboarding.setup.key.placeholder", defaultValue: "Paste your key", bundle: .localizedModule)
    }
    static var signInFailed: String {
        // retry-prompt-ok: the person starts it again only when they choose
        String(localized: "home.chiefOnboarding.setup.signIn.failed", defaultValue: "The sign-in did not finish. Try again.", bundle: .localizedModule)
    }
    static var defaultTag: String { String(localized: "home.chiefOnboarding.harness.default", defaultValue: "Default", bundle: .localizedModule) }
    static var model: String { String(localized: "home.chiefOnboarding.model", defaultValue: "Model", bundle: .localizedModule) }
    static var effort: String { String(localized: "home.chiefOnboarding.effort", defaultValue: "Effort", bundle: .localizedModule) }
    static var autoRoute: String { String(localized: "home.chiefOnboarding.autoRoute", defaultValue: "Auto-route subagents", bundle: .localizedModule) }
    static var autoRouteDetail: String {
        String(localized: "home.chiefOnboarding.autoRoute.detail", defaultValue: "Pick the best agent per task, such as Codex for code.",
               bundle: .localizedModule)
    }

    // The customize step. The modes' names are Settings' own (``SettingsSchema``).
    static var permissions: String { String(localized: "home.chiefOnboarding.permissions", defaultValue: "Permissions", bundle: .localizedModule) }
    static var editPhoto: String { String(localized: "home.chiefOnboarding.editPhoto", defaultValue: "Edit", bundle: .localizedModule) }
    static var name: String { String(localized: "home.chiefOnboarding.name", defaultValue: "Chief’s name", bundle: .localizedModule) }
    static var photo: String { String(localized: "home.chiefOnboarding.photo", defaultValue: "Change Chief’s photo", bundle: .localizedModule) }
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
    static var writeFailed: String {
        // retry-prompt-ok: the person's own answer, saved again only when they choose
        String(localized: "home.chiefOnboarding.writeFailed",
               defaultValue: "That didn’t save. Try again, or change it in Settings.", bundle: .localizedModule)
    }
}
