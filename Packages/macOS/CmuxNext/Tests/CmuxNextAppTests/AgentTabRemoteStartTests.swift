import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextAccount

@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextTabs
import Darwin
import Foundation
import Testing

/// The refusal table of a chat start on another machine: which refusals update the machine, the
/// folder list, and the teammate refusal.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct AgentTabRemoteStartTests {

    /// A Codex credential refused for an older machine's acpmux (cmux#45774) is answered by updating the machine.
    @Test func aCodexCredentialOnAnOlderCloudDaemonIsAnOlderDaemonRefusal() {
        #expect(AgentRemoteStartRefusal.olderDaemonCodes.contains(AgentSessionAttachError.codexCredentialsUnsupported))
    }

    @Test func theFolderListIsTheWorkspacesThenTheMachinesEachOnce() {
        let folders = AgentRemoteStartFolders(listed: ["/srv/app", "/home/cmux/work"],
                                              machine: ["/home/cmux/work", "/home/cmux/work/repo"]).merged
        #expect(folders == ["/srv/app", "/home/cmux/work", "/home/cmux/work/repo"])
    }

    /// Only an owner check's refusal becomes the teammate one, and only on a teammate's link; the
    /// owner check itself is never skipped (`host_unverified` stays for a machine of no known kind).
    @Test func onlyAnUnverifiedOwnerOnATeammatesLinkIsATeamRefusal() {
        #expect(AgentSessionAttachError.classified("agent_session.host_unverified", teammate: true) == "agent_session.team_vm_blocked")
        #expect(AgentSessionAttachError.classified("agent_session.host_unverified", teammate: false) == "agent_session.host_unverified")
        #expect(AgentSessionAttachError.classified("agent_session.timeout", teammate: true) == "agent_session.timeout")
        #expect(AgentRemoteStartRefusal.teamMachine(machine: "vm").userMessage.contains("teammate"))
    }
}
