import Foundation

/// Catalog rows whose feature this build removed with the Cloud machines (`palette.openCloudPane`, the Cloud
/// page as a pane), while the shared action catalog still lists them. (`artifacts.show` is bound again by the
/// App's Artifacts page; it stays listed here so a build without that page still launches.)
/// Each one still unbound when the App has bound its handlers is a typed "unavailable" placeholder, left out of
/// every context menu, so the App's handler coverage holds (a Debug build stops at launch on an unbound pane
/// action) and no menu offers a row that cannot run. A real bind made before this runs is kept.
@MainActor
public struct RemovedFeaturePlaceholders {
    public init() {}
    /// The two pane rows the launch check needs, then every row whose App handler left with the agent daemon
    /// (agent harness registry, agent chat session verbs, Stats, chat history pins, Move Sessions from Another
    /// Build) or the Cloud machines (team sessions, groups, machine verbs, the Chief's computer). A CLI call or
    /// the menu then says this build does not include the feature instead of naming an unbound action.
    public static let ids: [ActionID] = [
        "palette.openCloudPane",
        "artifacts.show",
        "agent.harness.addFromRegistry",
        "agent.harness.doctor",
        "agent.harness.remove",
        "agent.harness.restore",
        "agent.harness.setIcon",
        "agent.moveToMachine",
        "agentChat.renameSession",
        "agentChat.subagentLimit",
        "agentChat.toggleNotificationMute",
        "agentPane.deliverSecrets",
        "chief.toggleComputer",
        "cloud.chiefComputer",
        "cloud.computerControl",
        "cloud.group.memberRemove",
        "cloud.group.memberSet",
        "cloud.group.members",
        "cloud.team.archive",
        "cloud.team.copyLink",
        "cloud.team.follow",
        "cloud.team.members",
        "cloud.team.reassign",
        "cloud.team.session",
        "cloud.team.sessions",
        "cloud.team.showSection",
        "cloud.team.unfollow",
        "debug.envSecretsPlayground",
        "palette.addHarness",
        "palette.cloud.fork",
        "palette.cloud.handoff",
        "palette.cloud.ports",
        "palette.cloud.promoteTemplate",
        "palette.cloud.restore",
        "palette.cloud.snapshot",
        "palette.cloud.status",
        "palette.cloud.tools",
        "session.moveFromBuild",
        "sidebar.chat.togglePin",
        "stats.show",
    ]

    public static var reason: String {
        String(localized: "removedFeature.unavailable", defaultValue: "This build of cmux doesn't include this feature.", bundle: .localizedModule)
    }

    public static func bind(into registry: ActionRegistry) {
        let unbound = Set(registry.unboundActionIDs())
        for id in ids where unbound.contains(id) {
            registry.bindUnavailable(id, reason: reason)
            ActionTargetVisibility.hide(id, in: registry) { _ in true }
        }
    }
}
