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
               defaultValue: "Reply with Claude, Codex, Antigravity or Particle-1, or tap a card below.", bundle: .localizedModule)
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
        case HomeChiefOnboardingEngine.particle:
            String(localized: "home.chiefOnboarding.harness.particle", defaultValue: "Free hosted inference. Non-ZDR, shared for training.",
                   bundle: .localizedModule)
        case ChiefBackend.muse.id:
            String(localized: "home.chiefOnboarding.harness.muse", defaultValue: "Runs on this Mac with your Muse sign-in.", bundle: .localizedModule)
        case ChiefBackend.unii.id:
            String(localized: "home.chiefOnboarding.harness.unii", defaultValue: "Runs on your UniiChat account.", bundle: .localizedModule)
        default: ChiefBackend(id: id)?.hint
        }
    }
    static var antigravity: String { String(localized: "home.chiefOnboarding.harness.antigravity.title", defaultValue: "Antigravity", bundle: .localizedModule) }
    static var particle: String { String(localized: "home.chiefOnboarding.harness.particle.title", defaultValue: "Particle-1", bundle: .localizedModule) }
    static var freeTag: String { String(localized: "home.chiefOnboarding.harness.free", defaultValue: "Free", bundle: .localizedModule) }
    /// Particle-1's model, as the person's answer names it.
    static var particleModel: String { String(localized: "home.chiefOnboarding.harness.particle.model", defaultValue: "Non-ZDR", bundle: .localizedModule) }
    /// The notice under the harness cards while Particle-1 is picked: its title, in bold, then its line.
    static var particleNoticeTitle: String {
        String(localized: "home.chiefOnboarding.harness.particle.noticeTitle", defaultValue: "Free non-ZDR inference.", bundle: .localizedModule)
    }
    static var particleNotice: String {
        String(localized: "home.chiefOnboarding.harness.particle.notice",
               defaultValue: "Particle may retain prompts, files and outputs for training. Switch harnesses any time.", bundle: .localizedModule)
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
