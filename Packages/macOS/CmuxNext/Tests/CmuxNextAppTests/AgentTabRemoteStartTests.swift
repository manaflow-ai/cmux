import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextCloudUI
import CmuxNextCompat
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextTabs
import Darwin
import Foundation
import Testing

/// A Cloud chat's seed belongs to its starting harness. A different harness chosen before
/// the first Send must not receive that seed's model when the person keeps its default.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct AgentTabRemoteStartTests {
    @Test func aBoundChatFinishesItsCopyWhenThePageReconnects() async throws {
        let (tabs, key) = try makeTabs(seedCwd: "/home/dev/project")
        let ledger = CloudMovedChats()
        ledger.copied(.init(machineID: "vm", host: "registry:cloud-fixture", session: "", harness: "claude",
                            localRoot: "/local/project", localChat: "/local/project",
                            remoteFolder: "/home/dev/project", remoteChat: "/home/dev/project"))
        tabs.onRemoteChatStarted = { host, session, cwd, harness in
            ledger.started(host: host, session: session, remoteChat: cwd, harness: harness)
        }
        tabs.sessions[AgentTabKey(machine: "Cloud fixture", key: key)] = "remote-session"
        let existing = try await tabs.existingRemoteChat(key)
        #expect(existing?.session == "remote-session")
        #expect(ledger.entry(host: "registry:cloud-fixture", session: "remote-session")?.localRoot == "/local/project")
    }

    @Test func changingHarnessBeforeSendUsesItsDefaultModel() async throws {
        let request = try await start(harness: "codex", model: nil)
        #expect(request["harness"] as? String == "codex")
        #expect(request["model"] == nil, "the Claude seed's model was sent to Codex")
    }

    @Test(arguments: [nil, "claude"] as [String?])
    func keepingTheSeedHarnessKeepsItsModel(harness: String?) async throws {
        let request = try await start(harness: harness, model: nil)
        #expect(request["harness"] as? String == "claude")
        #expect(request["model"] as? String == "claude-seed-model")
    }

    @Test(arguments: [nil, "claude", "codex"] as [String?])
    func anExplicitModelWinsOverTheSeed(harness: String?) async throws {
        let request = try await start(harness: harness, model: "chosen-model")
        #expect(request["harness"] as? String == (harness ?? "claude"))
        #expect(request["model"] as? String == "chosen-model")
    }

    /// A chat with no folder of its own starts in the machine's work folder, as its daemon lists
    /// it (`agent-session-folders`), never the refusal "open a terminal there first".
    @Test func aChatWithNoFolderStartsInTheMachinesWorkFolder() async throws {
        let request = try await start(harness: nil, model: nil, seedCwd: nil, expectedCwd: "/home/cmux/work")
        #expect(request["harness"] as? String == "claude")
    }

    enum ClaudeStart: CaseIterable, Sendable { case appAutomatic, appExplicit, cliTargeted, cliTargetless }

    @Test(arguments: ClaudeStart.allCases)
    func claudeReadinessSendsTheExplicitAuthChoiceToTheVM(entry: ClaudeStart) async throws {
        let machine = CloudMachine(id: "Cloud fixture", displayName: "cloud-chats")
        let choices: [CloudSetup.Choice] = [.claudeMachineLogin, .gateway(family: "claude"), .organization(family: "claude")]
        for expected in choices {
            let team = expected != .claudeMachineLogin
            let setup = CloudSetup(read: { .init(personal: [], organization: expected == .organization(family: "claude") ? ["claude"] : []) })
            setup.claudeMachines = { [machine] }
            setup.readClaudeMachineLogin = { $0 == machine.id }
            setup.gateway = { expected == .gateway(family: "claude") ? ["claude"] : ["codex"] }
            let choice: CloudSetup.Choice
            switch entry {
            case .appAutomatic, .appExplicit:
                let draft = AgentPaneCloudStart(task: "test", cwd: nil, harness: "claude", key: "start")
                let placed = entry == .appExplicit ? draft.onMachine(machine.id) : draft
                _ = await setup.plannerReadiness(for: placed)
                choice = await setup.launchReadiness(for: placed.onMachine(machine.id)).choice
            case .cliTargeted, .cliTargetless:
                let request = CloudStartSessionRequest(machineID: entry == .cliTargeted ? machine.id : nil, agent: "claude")
                let preflight = try await request.preflight(setup: setup, scheme: "cmux")
                let usesName = entry == .cliTargetless && team
                #expect(preflight.machineID == (usesName ? nil : machine.id))
                let destination = try await preflight.freshNamedMachine(isFresh: { true }, refresh: {}, check: {}) {
                    $0 == machine.title ? machine.id : nil
                }
                let resolved = try #require(preflight.machineID ?? destination)
                #expect(resolved == machine.id)
                choice = await preflight.launchReadiness(setup: setup, machine: resolved).choice
            }
            #expect(choice == expected)
            let frame = try await start(harness: "claude", model: nil, launchChoice: choice)
            #expect(frame["claude_machine_login"] as? Bool == (team ? nil : true))
            #expect(frame["claude_team_route"] as? Bool == (team ? true : nil))
            #expect(frame["credentials"] == nil)
        }
    }

    /// The preflight's Claude login read is the start's: the launch's readiness on that machine asks it no second time.
    /// A machine the preflight did not find signed in is asked again (it may have come up since).
    @Test func theLaunchReadinessReusesThePreflightsClaudeLogin() async throws {
        var reads: [String] = []
        let setup = CloudSetup(read: { .init(personal: [], organization: []) })
        setup.claudeMachines = { [CloudMachine(id: "vm_a"), CloudMachine(id: "vm_b")] }
        setup.readClaudeMachineLogin = { reads.append($0); return $0 == "vm_b" }
        let preflight = try await CloudStartSessionRequest(machineID: "vm_b", agent: "claude").preflight(setup: setup, scheme: "cmux")
        #expect(reads == ["vm_b"])
        #expect(preflight.claudeSignedIn == ["vm_b"])
        #expect(preflight == CloudStartSessionRequest(machineID: "vm_b", agent: "claude"))
        #expect(await preflight.launchReadiness(setup: setup, machine: "vm_b").choice == .claudeMachineLogin)
        #expect(reads == ["vm_b"])
        _ = await preflight.launchReadiness(setup: setup, machine: "vm_a")
        #expect(reads == ["vm_b", "vm_a"])
    }

    @Test func aModernCloudDaemonReceivesNoFolderForRustToChoose() async throws {
        let request = try await start(harness: nil, model: nil, seedCwd: nil, expectedCwd: nil,
                                     supportsNoCwd: true, remoteFolder: "/home/cmux/work/stale-chat")
        #expect(request["cwd"] == nil)
    }

    /// A Cloud chat with no folder whose link cannot be read fails as that link, never as "it needs a
    /// folder" (Leo's NIGHTLY 4191131679101 said the folder sentence while its link to the machine was down).
    @Test func aNoFolderCloudStartWhoseLinkIsDownSaysSoNotNeedsFolder() async throws {
        struct LinkDown: Error {}
        let (tabs, key) = try makeTabs(seedCwd: nil)
        tabs.remoteFolder = { _ in nil }
        do {
            _ = try await tabs.startRemoteChat(key, machine: "Cloud fixture", ownerLink: { 1 }, endpoint: { throw LinkDown() })
            Issue.record("a start over a down link went through")
        } catch let refusal as AgentRemoteStartRefusal {
            #expect(refusal.code != AgentRemoteStartRefusal.folderNeededCode, "a down link was reported as needing a folder")
        } catch {}
        #expect(tabs.sessions[key] == nil)
    }

    /// A non-Cloud (SSH) host whose folder lookup fails keeps its Choose Folder refusal: only a Cloud
    /// owner link reports the link's own failure (router review F1 at 97804cba).
    @Test func aNonCloudHostWhoseFolderLookupFailsStillAsksForAFolder() async throws {
        struct LinkDown: Error {}
        let (tabs, key) = try makeTabs(seedCwd: nil)
        tabs.remoteFolder = { _ in nil }
        do {
            _ = try await tabs.startRemoteChat(key, machine: "SSH fixture", endpoint: { throw LinkDown() })
            Issue.record("a start with no folder went through")
        } catch let refusal as AgentRemoteStartRefusal {
            #expect(refusal.code == AgentRemoteStartRefusal.folderNeededCode)
        }
        #expect(tabs.sessions[key] == nil)
    }

    /// The folder refusal a no-folder start gives on an older Cloud daemon is one the start answers
    /// by updating the machine (``AgentRemoteStartCoordinator``), not one the person must pick around.
    @Test func aNoFolderStartOnAnOlderCloudDaemonIsAnOlderDaemonRefusal() {
        #expect(AgentRemoteStartRefusal.olderDaemonCodes.contains(AgentRemoteStartRefusal.folderNeededCode))
    }

    /// A Codex credential refused for an older machine's acpmux (cmux#45774) is answered by updating the machine.
    @Test func aCodexCredentialOnAnOlderCloudDaemonIsAnOlderDaemonRefusal() {
        #expect(AgentRemoteStartRefusal.olderDaemonCodes.contains(AgentSessionAttachClient.codexCredentialsUnsupported))
    }

    @Test func theFolderListIsTheWorkspacesThenTheMachinesEachOnce() {
        let folders = AgentRemoteStartFolders(listed: ["/srv/app", "/home/cmux/work"],
                                              machine: ["/home/cmux/work", "/home/cmux/work/repo"]).merged
        #expect(folders == ["/srv/app", "/home/cmux/work", "/home/cmux/work/repo"])
    }

    /// A teammate's Cloud machine (its link's `vm_kind: "team"`): the start is refused as a
    /// teammate's machine, so the card offers New Cloud Machine, and nothing reaches the machine
    /// (cmux#29214). The endpoint would fail the test if it were ever asked.
    @Test func aTeammatesMachineRefusesAsATeamMachineAndSendsNothing() async throws {
        let (tabs, key) = try makeTabs(seedCwd: "/home/dev/project")
        await #expect(throws: AgentRemoteStartRefusal.teamMachine(machine: "Team fixture")) {
            _ = try await tabs.startRemoteChat(key, machine: "Team fixture", ownerLink: { nil }, teammate: { true },
                                               endpoint: { Issue.record("a teammate's machine was dialed"); throw CancellationError() })
        }
        #expect(tabs.sessions[key] == nil)
    }

    /// Only an owner check's refusal becomes the teammate one, and only on a teammate's link; the
    /// owner check itself is never skipped (`host_unverified` stays for a machine of no known kind).
    @Test func onlyAnUnverifiedOwnerOnATeammatesLinkIsATeamRefusal() {
        #expect(AgentSessionAttachError.classified("agent_session.host_unverified", teammate: true) == "agent_session.team_vm_blocked")
        #expect(AgentSessionAttachError.classified("agent_session.host_unverified", teammate: false) == "agent_session.host_unverified")
        #expect(AgentSessionAttachError.classified("agent_session.timeout", teammate: true) == "agent_session.timeout")
        #expect(AgentRemoteStartRefusal.teamMachine(machine: "vm").userMessage.contains("teammate"))
    }

    /// A link's `vm_kind: "team"` answer names the machine a teammate's; an owner answer never does.
    @Test func aTeamAnswerIsATeammatesLinkAndAnOwnerAnswerIsNot() {
        let key = CloudLinkKey(machine: "vm")
        #expect(CloudLinkSocket(key: key, path: "/tmp/s", generation: nil, callerIsTeammate: true).callerIsTeammate)
        #expect(!CloudLinkSocket(key: key, path: "/tmp/s", generation: nil, callerOwnsVM: true, callerIsTeammate: true).callerIsTeammate)
        #expect(!CloudLinkSocket(key: key, path: "/tmp/s", generation: nil).callerIsTeammate)
    }

    private func makeTabs(seedCwd: String?) throws -> (AgentTabStore, String) {
        let store = DaemonStore()
        var tab = TabSnapshot(surface: 7, kind: .conversation, title: "New chat")
        tab.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "registry:cloud-fixture", harness: "claude"))
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [tab])])
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "Project", screens: [screen])]))
        let key = try #require(store.tab(surface: 7)?.id)
        let tabs = AgentTabStore(build: nil, registry: ActionRegistry(), environment: [
            AgentPaneSource.devURLVariable: "http://127.0.0.1:9",
            "CMUX_NEXT_AGENT_PANE_MOCK": "1",
        ], showcase: true)
        tabs.lookupScoped = { scoped in store.tab(id: scoped.key)?.agentSession.map { ($0, store) } }
        tabs.remoteSeeds[AgentTabKey(machine: "Cloud fixture", key: key)] = AgentPaneSeedSource(AgentPaneSeed(cwd: seedCwd, harness: "claude", model: "claude-seed-model"))
        return (tabs, key)
    }

    /// Exercise the tab store's first-Send route through the real attach client, including
    /// capability negotiation, and inspect the frame received by the remote daemon.
    private func start(harness: String?, model: String?, seedCwd: String? = "/home/dev/project",
                       expectedCwd: String? = "/home/dev/project", supportsNoCwd: Bool = false,
                       remoteFolder: String? = nil, launchChoice: CloudSetup.Choice = .fallback) async throws -> [String: Any] {
        let (tabs, key) = try makeTabs(seedCwd: seedCwd)
        tabs.remoteFolder = { _ in remoteFolder }
        tabs.cloudCredentials = CloudAgentCredentials()
        tabs.cloudCredentials?.use(choice: launchChoice, chat: key, machine: "Cloud fixture", harness: harness,
                                   claudeAuth: launchChoice.claudeAuth)
        var recorded: [(String, String, String?, String?)] = []
        tabs.onRemoteChatStarted = { recorded.append(($0, $1, $2, $3)) }
        let daemon = try RemoteStartDaemon(supportsNoCwd: supportsNoCwd)
        async let received = daemon.firstStart()
        let started = try await tabs.startRemoteChat(key, machine: "Cloud fixture", harness: harness, model: model,
                                                    ownerLink: { 1 }, endpoint: { DaemonEndpoint(socketPath: daemon.path) })
        #expect(started == AgentTabRemoteStart.Started(surface: 7, session: "remote-session"))
        #expect(tabs.sessions[key] == "remote-session")
        #expect(recorded.count == 1)
        #expect(recorded.first?.0 == "registry:cloud-fixture")
        #expect(recorded.first?.1 == "remote-session")
        #expect(recorded.first?.2 == expectedCwd)
        #expect(recorded.first?.3 == (harness ?? "claude"))
        let data = try await received
        let request = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(request["surface"] as? Int == 7)
        #expect(request["cwd"] as? String == expectedCwd)
        #expect(request["vm_kind"] as? String == "owner")
        return request
    }

    @Test func knownNoCwdSkipsListerAndKeepClientReturnsLiveStartClient() async throws {
        let (tabs, key) = try makeTabs(seedCwd: nil)
        let daemon = try RemoteStartDaemon(supportsNoCwd: true, expectAttach: true)
        let dials = Mutex<Int>(0)
        async let received = daemon.firstStart()
        let started = try await tabs.startRemoteChat(
            key, machine: "Cloud fixture", harness: "claude", model: nil,
            ownerLink: { 1 }, knownNoCwd: { true }, keepClient: true,
            endpoint: {
                dials.withLock { $0 += 1 }
                return DaemonEndpoint(socketPath: daemon.path)
            }
        )
        #expect(started == AgentTabRemoteStart.Started(surface: 7, session: "remote-session"))
        #expect(dials.withLock { $0 } == 1, "knownNoCwd skips the throwaway lister connection")
        let kept = try #require(started.takeClient?(), "keepClient preserves the connected start client")
        #expect(started.takeClient?() == nil, "kept start client is handed to at most one consumer")
        let attachData = try await kept.attach(afterSeq: nil, beforeSeq: nil, limit: nil, kinds: nil) { _, _ in }
        let attachReply = try #require(try JSONSerialization.jsonObject(with: attachData) as? [String: Any])
        #expect(attachReply["session"] as? String == "remote-session")
        #expect(dials.withLock { $0 } == 1, "first attach reuses the start socket without redialing")
        await kept.close()
        let data = try await received
        let request = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(request["cwd"] == nil)
    }
}

/// Bounded socket connections (a folder lookup's, then the start's), answering the handshake, the
/// machine's folders and a successful remote start.
/// Blocking socket reads run on a dedicated thread; only received bytes cross back to the test.
private nonisolated final class RemoteStartDaemon: Sendable {
    let path: String
    let supportsNoCwd: Bool
    let expectAttach: Bool
    private let descriptor: Int32

    init(supportsNoCwd: Bool = false, expectAttach: Bool = false) throws {
        self.supportsNoCwd = supportsNoCwd
        self.expectAttach = expectAttach
        path = NSTemporaryDirectory() + "remote-start-\(UUID().uuidString.prefix(8)).sock"
        descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.EMFILE) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: path.utf8.prefix(buffer.count - 1))
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(descriptor, 1) == 0 else {
            Darwin.close(descriptor)
            unlink(path)
            throw POSIXError(.EADDRNOTAVAIL)
        }
    }

    func firstStart() async throws -> Data {
        let descriptor = descriptor
        let path = path
        let noCwdCapability = self.supportsNoCwd
        let waitForAttach = self.expectAttach
        let line: Data? = await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                let line = Self.serve(descriptor, until: Date().addingTimeInterval(20),
                                      supportsNoCwd: noCwdCapability, expectAttach: waitForAttach)
                // The serving thread alone owns closure. It has already closed its accepted
                // socket before these bytes return; no cleanup retains an fd that can be reused.
                Darwin.close(descriptor)
                unlink(path)
                continuation.resume(returning: line)
            }
        }
        return try #require(line, "agent-session-start never reached the remote daemon")
    }

    private static func readable(_ descriptor: Int32, until deadline: Date) -> Bool {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { return false }
        var entry = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        return poll(&entry, 1, Int32(remaining * 1000)) > 0
    }

    private static func serve(_ listener: Int32, until deadline: Date, supportsNoCwd: Bool, expectAttach: Bool) -> Data? {
        while readable(listener, until: deadline) {
            let client = accept(listener, nil, nil)
            guard client >= 0 else { return nil }
            if let line = serveClient(client, until: deadline, supportsNoCwd: supportsNoCwd, expectAttach: expectAttach) { return line }
        }
        return nil
    }

    /// One connection until it closes (nil) or sends its start (and optional follow-up attach).
    private static func serveClient(_ client: Int32, until deadline: Date, supportsNoCwd: Bool, expectAttach: Bool) -> Data? {
        defer { Darwin.close(client) }
        var noSignal: Int32 = 1
        _ = setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        var startLine: Data?
        while readable(client, until: deadline) {
            let count = recv(client, &chunk, chunk.count, 0)
            guard count > 0 else { return nil }
            buffer.append(contentsOf: chunk[0..<count])
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                guard let frame = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let id = frame["id"], let command = frame["cmd"] as? String else { return nil }
                let data: [String: Any]
                switch command {
                case "identify":
                    var capabilities = [
                        "agent-session-attach-v1", "agent-session-start-v1",
                        "agent-session-start-model-v1", "agent-session-start-vm-kind-v1", "agent-session-folders-v1",
                        AgentSessionAttachClient.startClaudeMachineLoginCapability, AgentSessionAttachClient.startClaudeTeamRouteCapability,
                    ]
                    if supportsNoCwd { capabilities.append("agent-session-start-no-cwd-v1") }
                    data = ["app": "cmux-tui", "protocol": 12, "generation": "remote-start-fixture", "capabilities": capabilities]
                case "agent-session-folders": data = ["default": "/home/cmux/work", "folders": ["/home/cmux/work"]]
                case "agent-session-start": data = ["session": "remote-session"]
                case "agent-session-attach": data = ["session": "remote-session", "records": []]
                default: data = [:]
                }
                guard var reply = try? JSONSerialization.data(withJSONObject: ["id": id, "ok": true, "data": data]) else { return nil }
                reply.append(0x0A)
                guard reply.withUnsafeBytes({ send(client, $0.baseAddress, reply.count, 0) }) == reply.count else { return nil }
                if command == "agent-session-start" {
                    if !expectAttach { return line }
                    startLine = line
                } else if command == "agent-session-attach", let startLine {
                    return startLine
                }
            }
        }
        return nil
    }
}
