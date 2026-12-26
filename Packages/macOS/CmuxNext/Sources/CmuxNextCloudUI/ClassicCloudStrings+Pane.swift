import Foundation

/// The words of the pane's header, list and row menus.
nonisolated extension ClassicCloudStrings {
    static var activeTeam: String { String(localized: "cloud.classic.activeTeam", defaultValue: "Active team", table: "Cloud", bundle: .localizedModule) }
    static var closeTab: String { String(localized: "cloud.classic.closeTab", defaultValue: "Close Tab…", table: "Cloud", bundle: .localizedModule) }
    static var closeWorkspace: String { String(localized: "cloud.classic.closeWorkspace", defaultValue: "Close Workspace…", table: "Cloud", bundle: .localizedModule) }
    static var clearName: String { String(localized: "cloud.classic.clearName", defaultValue: "Clear", table: "Cloud", bundle: .localizedModule) }
    static var closeConfirm: String { String(localized: "cloud.classic.closeConfirm", defaultValue: "Close", table: "Cloud", bundle: .localizedModule) }
    static var closeWorkspaceOne: String { String(localized: "cloud.classic.closeWorkspaceOne", defaultValue: "Its terminal is killed with it.", table: "Cloud", bundle: .localizedModule) }
    static var closeWorkspaceOther: String { String(localized: "cloud.classic.closeWorkspaceOther", defaultValue: "All its terminals are killed with it.", table: "Cloud", bundle: .localizedModule) }
    static func closeWorkspaceTitle(_ name: String) -> String { String(localized: "cloud.classic.closeWorkspaceTitle", defaultValue: "Close workspace “\(name)”?", table: "Cloud", bundle: .localizedModule) }
    static var killConfirm: String { String(localized: "cloud.classic.killConfirm", defaultValue: "Kill", table: "Cloud", bundle: .localizedModule) }
    static var killTerminalBody: String { String(localized: "cloud.classic.killTerminalBody", defaultValue: "The process ends on the machine, everywhere it is shown.", table: "Cloud", bundle: .localizedModule) }
    static func killTerminalTitle(_ name: String) -> String { String(localized: "cloud.classic.killTerminalTitle", defaultValue: "Kill terminal “\(name)”?", table: "Cloud", bundle: .localizedModule) }
    static var copySurfaceID: String { String(localized: "cloud.classic.copySurfaceID", defaultValue: "Copy Surface ID", table: "Cloud", bundle: .localizedModule) }
    static var copyWorkspaceID: String { String(localized: "cloud.classic.copyWorkspaceID", defaultValue: "Copy Workspace ID", table: "Cloud", bundle: .localizedModule) }
    static var emptyDetail: String { String(localized: "cloud.classic.emptyDetail", defaultValue: "A machine is a persistent cloud computer. It keeps your files forever and costs nothing while it sleeps.", table: "Cloud", bundle: .localizedModule) }
    static var invite: String { String(localized: "cloud.classic.invite", defaultValue: "Invite", table: "Cloud", bundle: .localizedModule) }
    static var invitePeople: String { String(localized: "cloud.classic.invitePeople", defaultValue: "Invite people to your team", table: "Cloud", bundle: .localizedModule) }
    static var kindDesktop: String { String(localized: "cloud.classic.kindDesktop", defaultValue: "Desktop", table: "Cloud", bundle: .localizedModule) }
    static var kindTerminal: String { String(localized: "cloud.classic.kindTerminal", defaultValue: "Terminal", table: "Cloud", bundle: .localizedModule) }
    static var listFailed: String { String(localized: "cloud.classic.listFailed", defaultValue: "Couldn't load machines", table: "Cloud", bundle: .localizedModule) }
    static var loadingMachines: String { String(localized: "cloud.classic.loadingMachines", defaultValue: "Loading machines…", table: "Cloud", bundle: .localizedModule) }
    static var newCloudMachine: String { String(localized: "cloud.classic.newCloudMachine", defaultValue: "New Cloud Machine", table: "Cloud", bundle: .localizedModule) }
    static var newTerminalHere: String { String(localized: "cloud.classic.newTerminalHere", defaultValue: "New Terminal Here", table: "Cloud", bundle: .localizedModule) }
    static var noPortsHelp: String { String(localized: "cloud.classic.noPortsHelp", defaultValue: "Start a web server on this machine, then refresh.", table: "Cloud", bundle: .localizedModule) }
    static var noTeam: String { String(localized: "cloud.classic.noTeam", defaultValue: "No team", table: "Cloud", bundle: .localizedModule) }
    static var openInNewPane: String { String(localized: "cloud.classic.openInNewPane", defaultValue: "Open in New Pane", table: "Cloud", bundle: .localizedModule) }
    static var openInNewTab: String { String(localized: "cloud.classic.openInNewTab", defaultValue: "Open in New Tab", table: "Cloud", bundle: .localizedModule) }
    static var openPortHelp: String { String(localized: "cloud.classic.openPortHelp", defaultValue: "Open in cmux. No VPN setup needed.", table: "Cloud", bundle: .localizedModule) }
    static var openShell: String { String(localized: "cloud.classic.openShell", defaultValue: "Open Shell", table: "Cloud", bundle: .localizedModule) }
    static var openWorkspace: String { String(localized: "cloud.classic.openWorkspace", defaultValue: "Open Workspace", table: "Cloud", bundle: .localizedModule) }
    static var portsFailedHelp: String { String(localized: "cloud.classic.portsFailedHelp", defaultValue: "The port scan failed; a service may still be listening. Refresh to check again.", table: "Cloud", bundle: .localizedModule) }
    static var showError: String { String(localized: "cloud.classic.showError", defaultValue: "Show Error…", table: "Cloud", bundle: .localizedModule) }
    static var switchingTeams: String { String(localized: "cloud.classic.switchingTeams", defaultValue: "Switching teams…", table: "Cloud", bundle: .localizedModule) }
    static var usageTitle: String { String(localized: "cloud.classic.usageTitle", defaultValue: "Usage", table: "Cloud", bundle: .localizedModule) }
    static var usageUnavailable: String { String(localized: "cloud.classic.usageUnavailable", defaultValue: "Token usage unavailable", table: "Cloud", bundle: .localizedModule) }
    static var viewPlans: String { String(localized: "cloud.classic.viewPlans", defaultValue: "View Plans", table: "Cloud", bundle: .localizedModule) }
    static var agentUpdates: String { String(localized: "cloud.classic.agentUpdates", defaultValue: "How agents stay up to date", table: "Cloud", bundle: .localizedModule) }
    static var agentUpdatesHelp: String { String(localized: "cloud.classic.agentUpdatesHelp", defaultValue: "Updates Claude Code, Codex, OpenCode, Pi, and agent-browser when you connect, at most once a day, 3 days after each release.", table: "Cloud", bundle: .localizedModule) }
    static var createFailedHelp: String { String(localized: "cloud.classic.createFailedHelp", defaultValue: "The machine was not created. Classic Cloud answered:", table: "Cloud", bundle: .localizedModule) }
    static var createTeam: String { String(localized: "cloud.classic.createTeam", defaultValue: "Create Team", table: "Cloud", bundle: .localizedModule) }
    static var createTeamMenu: String { String(localized: "cloud.classic.createTeamMenu", defaultValue: "Create Team…", table: "Cloud", bundle: .localizedModule) }
    static var createTeamHelp: String { String(localized: "cloud.classic.createTeamHelp", defaultValue: "The new team becomes your active team.", table: "Cloud", bundle: .localizedModule) }
    static var inviteAdmin: String { String(localized: "cloud.classic.inviteAdmin", defaultValue: "Admin", table: "Cloud", bundle: .localizedModule) }
    static var inviteCopyLink: String { String(localized: "cloud.classic.inviteCopyLink", defaultValue: "Copy Link", table: "Cloud", bundle: .localizedModule) }
    static var inviteEmails: String { String(localized: "cloud.classic.inviteEmails", defaultValue: "Email, comma separated", table: "Cloud", bundle: .localizedModule) }
    static var inviteHelp: String { String(localized: "cloud.classic.inviteHelp", defaultValue: "Members share this team's Cloud machines. Your Mac stays private.", table: "Cloud", bundle: .localizedModule) }
    static var inviteLinkCopied: String { String(localized: "cloud.classic.inviteLinkCopied", defaultValue: "Invite link copied. Anyone with it joins as a member for 7 days.", table: "Cloud", bundle: .localizedModule) }
    static var inviteManage: String { String(localized: "cloud.classic.inviteManage", defaultValue: "Manage Members…", table: "Cloud", bundle: .localizedModule) }
    static var inviteMember: String { String(localized: "cloud.classic.inviteMember", defaultValue: "Member", table: "Cloud", bundle: .localizedModule) }
    static var inviteNotAdmin: String { String(localized: "cloud.classic.inviteNotAdmin", defaultValue: "Only team admins can invite.", table: "Cloud", bundle: .localizedModule) }
    static var inviteRole: String { String(localized: "cloud.classic.inviteRole", defaultValue: "Join as", table: "Cloud", bundle: .localizedModule) }
    static var inviteSeatsFull: String { String(localized: "cloud.classic.inviteSeatsFull", defaultValue: "No seats left on this plan. Upgrade to Team to invite more.", table: "Cloud", bundle: .localizedModule) }
    static var inviteSend: String { String(localized: "cloud.classic.inviteSend", defaultValue: "Send Invite", table: "Cloud", bundle: .localizedModule) }
    static var isolation: String { String(localized: "cloud.classic.isolation", defaultValue: "How machines are isolated", table: "Cloud", bundle: .localizedModule) }
    static var isolationHelp: String { String(localized: "cloud.classic.isolationHelp", defaultValue: "Each machine is its own microVM. You have root inside it. Model API keys stay at the network edge and never enter the machine.", table: "Cloud", bundle: .localizedModule) }
    static var keepUpdatedShort: String { String(localized: "cloud.classic.keepUpdatedShort", defaultValue: "Keep up to date", table: "Cloud", bundle: .localizedModule) }
    static var label: String { String(localized: "cloud.classic.label", defaultValue: "Label", table: "Cloud", bundle: .localizedModule) }
    static var networkLive: String { String(localized: "cloud.classic.networkLive", defaultValue: "Changes apply without restarting the machine.", table: "Cloud", bundle: .localizedModule) }
    static var renameHelp: String { String(localized: "cloud.classic.renameHelp", defaultValue: "The label is display-only. The machine keeps its name as its address.", table: "Cloud", bundle: .localizedModule) }
    static var teamName: String { String(localized: "cloud.classic.teamName", defaultValue: "Team name", table: "Cloud", bundle: .localizedModule) }

    static func createdBy(_ name: String) -> String { String(format: String(localized: "cloud.classic.createdBy", defaultValue: "by %@", table: "Cloud", bundle: .localizedModule), name) }
    static func createFailed(_ name: String) -> String { String(format: String(localized: "cloud.classic.createFailed", defaultValue: "Couldn't create %@", table: "Cloud", bundle: .localizedModule), name) }
    static func planIncludes(_ count: Int) -> String {
        count == 1 ? String(localized: "cloud.classic.planIncludesOne", defaultValue: "Your plan includes 1 machine", table: "Cloud", bundle: .localizedModule)
            : String(format: String(localized: "cloud.classic.planIncludes", defaultValue: "Your plan includes %d machines", table: "Cloud", bundle: .localizedModule), count)
    }
    static func usage(cost: String, tokens: String, days: Int) -> String { String(format: String(localized: "cloud.classic.usageLine", defaultValue: "%1$@ · %2$@ tokens · %3$dd", table: "Cloud", bundle: .localizedModule), cost, tokens, days) }
    static func inviteFailed(_ emails: String) -> String { String(format: String(localized: "cloud.classic.inviteFailed", defaultValue: "Could not invite: %@", table: "Cloud", bundle: .localizedModule), emails) }
    static func inviteSeatsOpen(_ open: Int, of limit: Int) -> String { String(format: String(localized: "cloud.classic.inviteSeatsOpen", defaultValue: "%1$d of %2$d seats open on this plan.", table: "Cloud", bundle: .localizedModule), open, limit) }
    static func inviteSent(_ emails: String) -> String { String(format: String(localized: "cloud.classic.inviteSent", defaultValue: "Sent to %@", table: "Cloud", bundle: .localizedModule), emails) }
    static func inviteTo(_ team: String) -> String { String(format: String(localized: "cloud.classic.inviteTo", defaultValue: "Invite to %@", table: "Cloud", bundle: .localizedModule), team) }
    static func renameTitle(_ name: String) -> String { String(format: String(localized: "cloud.classic.renameTitle", defaultValue: "Rename “%@”", table: "Cloud", bundle: .localizedModule), name) }
    static func signedInAs(_ email: String) -> String { String(format: String(localized: "cloud.classic.signedInAs", defaultValue: "Signed in as %@", table: "Cloud", bundle: .localizedModule), email) }

    /// "Presets: 2 · Domains: 3 · IP ranges: 1", which opens the lists.
    static func allowlistSummary(_ policy: ClassicCloudNetworkPolicy) -> String {
        String(format: String(localized: "cloud.classic.allowlistSummary", defaultValue: "Presets: %1$d · Domains: %2$d · IP ranges: %3$d", table: "Cloud", bundle: .localizedModule),
               policy.presets.count, policy.domains.count, policy.ranges.count)
    }

    /// Whether the machine has the saved rules; nil: classic did not say.
    static func networkState(_ state: String?) -> String? {
        switch state {
        case "applied": String(localized: "cloud.classic.networkApplied", defaultValue: "Applied", table: "Cloud", bundle: .localizedModule)
        case "pending": String(localized: "cloud.classic.networkPending", defaultValue: "Applying…", table: "Cloud", bundle: .localizedModule)
        case "failed": String(localized: "cloud.classic.networkFailed", defaultValue: "Not applied", table: "Cloud", bundle: .localizedModule)
        default: nil
        }
    }
}
