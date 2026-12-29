public import CmuxNextDaemon
public import Foundation
public import Observation
import CmuxNextCompat

/// The agent last picked on the new tab screen, kept on this Mac across
/// relaunches (decision Q3: app-local memory; one input without a mode,
/// R86). Client view state, so it never reaches the daemon; the iPhone host hands the
/// last picks to acpmux (memory only) so a phone's New Agent Chat starts where this
/// Mac's does (`_acpmux/new_chat_picks_set`).
/// Also the harness and model picked last, anywhere and per folder (`AgentPaneLastPicks`): the
/// agent pages' own storage ends with the launch, so the app keeps them.
/// Also the template each window's dots last picked (cx-l1jv), for that
/// window's next pages; it lives as long as the window.
@MainActor
@Observable
public final class NewTabChoiceMemory {
    private static let agentKey = "newTab.lastAgent"
    private static let picksKey = "newTab.lastPicks"
    private static let harnessHintKey = "newTab.harnessHintDismissed"
    public static let postOnboardingAgentsKey = "newTab.postOnboardingAgentsPending"
    private static let startedProjectKey = "newTab.startedProject"
    private static let cloudStartedProjectKey = "newTab.cloudStartedProject"
    @ObservationIgnored private let defaults: UserDefaults
    /// Bumped by each remembered pick, so an observer (the iPhone host's sync of the last
    /// picks to acpmux) reads ``agent`` and ``picks`` again.
    public private(set) var revision = 0

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var agent: String? {
        _ = revision
        return defaults.string(forKey: Self.agentKey).flatMap { $0.isEmpty ? nil : $0 }
    }

    public var picks: AgentPaneLastPicks? {
        _ = revision
        return defaults.data(forKey: Self.picksKey).flatMap(AgentPaneLastPicks.init(stored:))
    }

    /// Integrate a harness was dismissed on a New Tab page (Leo 2026-10-12: the dismissal sticks).
    public var harnessHintDismissed: Bool { defaults.bool(forKey: Self.harnessHintKey) }

    /// One-time inline agent setup below the New Tab composer right after immersive onboarding exits.
    public var postOnboardingAgentsPending: Bool { defaults.bool(forKey: Self.postOnboardingAgentsKey) }

    /// The project of the chat the person last picked and started from a composer (Leo 2026-10-21:
    /// "your recently PICKED AND STARTED CHAT"). Only a page's `started` writes it; workspaces and
    /// chats agents, the CLI or the socket make never do.
    public var startedProject: String? {
        _ = revision
        return defaults.string(forKey: Self.startedProjectKey).flatMap { $0.hasPrefix("/") ? $0 : nil }
    }

    /// The agent, model and level the person last picked for Cloud (``AgentPaneLastPicks/cloud``).
    public var cloudAgent: AgentPaneLastPicks.Pick? { picks?.cloud }

    /// The permission mode last picked for a new chat, per bucket and agent (``AgentPaneLastPicks/newChatModes``).
    public var newChatModes: [String: [String: String]]? { picks?.newChatModes }

    /// The GitHub repositories added as projects, newest first (``AgentPaneLastPicks/addedRepos``).
    public var addedRepos: [AgentPaneLastPicks.AddedRepo]? { picks?.addedRepos }

    /// The folder or GitHub repository (`github:owner/name`) the person last started a Cloud chat in (`newTab.remember`
    /// `cloudStarted`): a page with Cloud picked starts there, apart from This Mac's ``startedProject`` (cmux#53226).
    public var cloudStartedProject: String? {
        _ = revision
        return defaults.string(forKey: Self.cloudStartedProjectKey).flatMap { AgentPaneRememberedPick.isCloudPick($0) ? $0 : nil }
    }

    /// A value the page should never send (empty, too long) is ignored. Every agent pick, also on its
    /// own default, is the next New Tab's; one naming no model keeps the last pick's model on that agent.
    public func remember(_ pick: AgentPaneRememberedPick) {
        if pick.dismissesHarnessHint { defaults.set(true, forKey: Self.harnessHintKey) }
        if pick.dismissesPostOnboardingAgents { defaults.set(false, forKey: Self.postOnboardingAgentsKey) }
        if let started = pick.started, started.hasPrefix("/"), started.count <= 4096 {
            defaults.set(started, forKey: Self.startedProjectKey)
            revision += 1
        }
        if let cloud = pick.cloudStarted, AgentPaneRememberedPick.isCloudPick(cloud) {
            defaults.set(cloud, forKey: Self.cloudStartedProjectKey)
            revision += 1
        }
        if let mode = pick.newChatMode {
            var picks = picks ?? AgentPaneLastPicks()
            if picks.record(mode), let data = picks.stored {
                defaults.set(data, forKey: Self.picksKey)
                revision += 1
            }
        }
        if let repo = pick.addedRepo {
            var picks = picks ?? AgentPaneLastPicks()
            if picks.record(repo), let data = picks.stored {
                defaults.set(data, forKey: Self.picksKey)
                revision += 1
            }
        }
        guard !pick.agent.isEmpty, pick.agent.count <= 128 else { return }
        defer { revision += 1 }
        var picks = picks ?? AgentPaneLastPicks()
        if pick.forCloud {
            // Cloud's own bucket: this Mac's last agent and picks stay as they were.
            let model = pick.model ?? (picks.cloud?.harness == pick.agent ? picks.cloud?.model : nil) ?? AgentPaneLastPicks.defaultModel
            let effort = pick.effort ?? (picks.cloud?.harness == pick.agent ? picks.cloud?.effort : nil)
            picks.cloud = .init(harness: pick.agent, model: model, effort: effort)
        } else if pick.harnessOnly {
            // A started chat's pick: its harness comes back on it; the New Tab's agent and picks stay.
            let model = pick.model ?? picks.harnesses.last(where: { $0.harness == pick.agent })?.model ?? AgentPaneLastPicks.defaultModel
            picks.recordHarness(.init(harness: pick.agent, model: model))
        } else {
            defaults.set(pick.agent, forKey: Self.agentKey)
            let model = pick.model ?? picks.lastModel(harness: pick.agent, folder: pick.folder) ?? AgentPaneLastPicks.defaultModel
            picks.record(.init(harness: pick.agent, model: model), folder: pick.folder)
        }
        if let data = picks.stored { defaults.set(data, forKey: Self.picksKey) }
    }
}

/// The `newTab.lastPicks` blob ``NewTabChoiceMemory`` keeps, as JSON: decoded and encoded by this nonisolated value
/// type, not in the memory's main-actor code.
nonisolated extension AgentPaneLastPicks {
    /// The picks a stored blob holds; nil when it holds none.
    init?(stored data: Data) {
        guard let picks = try? JSONCoders.decode(Self.self, from: data) else { return nil }
        self = picks
    }

    /// These picks as the stored blob; nil when they do not encode.
    var stored: Data? { try? JSONCoders.encode(self) }
}

public extension AgentPaneNewTab {
    /// The page starting where the person last started a chat, per mode: This Mac's project and Cloud's own last
    /// pick (cmux#53226). nil (another machine's page) names neither.
    @MainActor func startingIn(_ choices: NewTabChoiceMemory?) -> AgentPaneNewTab {
        var page = startingIn(choices?.startedProject, cloud: choices?.cloudStartedProject)
        if choices?.postOnboardingAgentsPending == true {
            page.postOnboardingAgents = true
        }
        return page
    }
}
