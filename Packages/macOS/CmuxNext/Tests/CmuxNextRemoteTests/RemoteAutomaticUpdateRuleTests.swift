import CmuxNextRemote
import Foundation
import Testing

/// cx-3r9mt, Leo 2026-10-21 ("ACCEPT IT BREAKING AT SOME POINT BUT IT RESUMES WHATEVER IT
/// INTERRUPTED"): an older machine gets the app's build on connect even while it runs agents, so a
/// fix in the machine's cmux-tui reaches a busy machine without a click.
@Suite struct RemoteAutomaticUpdateRuleTests {
    private func status(_ fields: String) -> RemoteAgentDaemonStatus {
        RemoteAgentDaemonStatus(json: #"{"running":true,"ready":true,"agentHosts":true,"# + fields + "}")!
    }

    @Test func aMachineRunningAgentsAndPeerSessionsIsUpdated() {
        let busy = status(#""liveAgents":3,"remoteSessions":1,"personKey":false"#)
        #expect(busy.mayUpdateAutomatically(ownInstance: nil))
    }

    @Test func aMachineHoldingThisAppsOwnKeyIsUpdated() {
        let ours = status(#""liveAgents":1,"remoteSessions":0,"personKey":true,"personInstance":"mac-a""#)
        #expect(ours.mayUpdateAutomatically(ownInstance: "mac-a"))
    }

    @Test func aMachineHoldingAnotherClientsKeyIsLeftToThePerson() {
        let theirs = status(#""liveAgents":0,"remoteSessions":0,"personKey":true,"personInstance":"mac-b""#)
        #expect(!theirs.mayUpdateAutomatically(ownInstance: "mac-a"))
    }

    @Test func aMachineWithNoAgentDaemonIsUpdated() {
        let stopped = RemoteAgentDaemonStatus(json: #"{"running":false,"personKey":true,"personInstance":"mac-b"}"#)!
        #expect(stopped.mayUpdateAutomatically(ownInstance: "mac-a"))
    }
}

/// Which answers of the check install, and which are asked again on the next connect.
@Suite struct RemoteAutoUpdateLedgerTests {
    @Test(arguments: [
        (RemoteAutomaticUpdate.install("build"), "build" as String?, false), (.leftToThatMac, nil, false), (.offer, nil, false),
        (.none, nil, true), (.unreadable, nil, true),
    ])
    func onlyAnInstallAnswerInstalls(_ update: RemoteAutomaticUpdate, _ installs: String?, _ askedAgain: Bool) {
        var ledger = RemoteAutoUpdateLedger()
        #expect(ledger.identityToInstall(update, for: "machine|commit") == installs)
        #expect(ledger.mayTry("machine|commit") == askedAgain)
    }
}

/// A new chat's start on a machine that runs agents: they are handed over to a run with this app's key,
/// never one that takes another client's key away or ends a peer's session.
@Suite struct RemoteNewChatHandoffRuleTests {
    private func status(_ fields: String) -> RemoteAgentDaemonStatus {
        RemoteAgentDaemonStatus(json: #"{"running":true,"ready":true,"agentHosts":true,"liveAgents":2,"# + fields + "}")!
    }

    @Test func anUnkeyedRunOrThisAppsOwnIsHandedOver() {
        #expect(status(#""remoteSessions":0,"personKey":false"#).mayHandOffForNewChat(ownInstance: nil))
        #expect(status(#""remoteSessions":0,"personKey":true,"personInstance":"ours""#).mayHandOffForNewChat(ownInstance: "ours"))
    }

    @Test func anotherClientsRunStays() {
        let theirs = status(#""remoteSessions":0,"personKey":true,"personInstance":"theirs""#)
        #expect(!theirs.mayHandOffForNewChat(ownInstance: "ours"))
        #expect(!theirs.mayHandOffForNewChat(ownInstance: nil))
        #expect(!status(#""remoteSessions":0,"personKey":true"#).mayHandOffForNewChat(ownInstance: nil))
    }

    @Test func aRunThatWouldLoseWorkStays() {
        #expect(!status(#""remoteSessions":1,"personKey":false"#).mayHandOffForNewChat(ownInstance: nil))
        #expect(!status(#""personKey":false"#).mayHandOffForNewChat(ownInstance: nil))
        let noHosts = RemoteAgentDaemonStatus(json: #"{"running":true,"ready":true,"agentHosts":false,"liveAgents":1,"remoteSessions":0}"#)!
        #expect(!noHosts.mayHandOffForNewChat(ownInstance: nil))
        let starting = RemoteAgentDaemonStatus(json: #"{"running":true,"ready":false,"agentHosts":true,"liveAgents":1,"remoteSessions":0}"#)!
        #expect(!starting.mayHandOffForNewChat(ownInstance: nil))
    }

    @Test func theKeyedRunIsRememberedAcrossLaunches() throws {
        let suite = "remote-keyed-runs-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        RemoteKeyedRuns(defaults: defaults).remember("run-1", machine: "ssh-a")
        #expect(RemoteKeyedRuns(defaults: defaults).instance(machine: "ssh-a") == "run-1")
        #expect(RemoteKeyedRuns(defaults: defaults).instance(machine: "ssh-b") == nil)
        RemoteKeyedRuns(defaults: defaults).remember("run-2", machine: "ssh-a")
        #expect(RemoteKeyedRuns(defaults: defaults).instance(machine: "ssh-a") == "run-2")
    }
}

/// The handoff after an install stops the machine's agent daemon as an update restart, so a chat
/// waiting on a provider retry resumes in the new run (a plain shutdown records
/// `auto_resume_stopped`, and the new run does not resume it).
@Suite struct RemoteAgentDaemonHandoffCommandTests {
    @Test func theHandoffAsksForAnUpdateRestart() {
        let command = RemoteAgentDaemonStatus.shutdownKeepingAgents(binary: "~/.local/bin/cmux-tui")
        #expect(command.hasPrefix("out=$(~/.local/bin/cmux-tui acp daemon shutdown --keep-agents --restart </dev/null 2>&1)"))
    }

    @Test func anOlderCLIWithoutRestartFallsBackToKeepAgents() {
        let command = RemoteAgentDaemonStatus.shutdownKeepingAgents(binary: "~/.local/bin/cmux-tui")
        #expect(command.contains(#"*"unexpected argument '--restart'"*) ~/.local/bin/cmux-tui acp daemon shutdown --keep-agents </dev/null"#))
    }
}
