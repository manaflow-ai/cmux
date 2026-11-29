import AppKit
import CmuxNextActions
import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextCloud
import CmuxNextCloudUI
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextHostedChief
import CmuxNextSettings
import Foundation
import Testing

/// `cmux cloud start-session` (Lawrence: "start new VMs from acp chat"): its arguments are checked
/// before anything starts, an agent's run asks nobody by default and, with
/// `cloud.agentsStartWithoutAsking` off, asks in its own chat, and every failure names the machine
/// and the agent and gives the command to run next.
@MainActor @Suite(.serialized)
struct CloudStartSessionTests {
    static func fixture() -> (services: AppServices, session: CloudMachineSession) {
        let services = MachineIconTests.services()
        AppActions.bind(services)
        return (services, MachineIconTests.cloudMachine(services, id: "vm-start-\(UUID().uuidString.prefix(8))"))
    }

    static let account: [String?] = ["user-1", "team-1"]

    /// The person turned `cloud.agentsStartWithoutAsking` off (it is on by default): an agent's run asks first.
    static func askingFirst(_ services: AppServices) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-start-ask-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("cmux.json")
        try Data(#"{"cloud":{"agentsStartWithoutAsking":false}}"#.utf8).write(to: url)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        await settings.reload()
        services.settings = settings
        try #require(!CloudAgentStartSetting().delegated(in: settings.snapshot.root))
    }

    static let asked = CloudStartSession.Request(machineID: "vm-x", name: nil, agent: "claude", cwd: nil).asked(machine: "dev")

    static func invocation(target: String? = nil, _ arguments: [String: ActionValue], origin: ActionOrigin = .cli, agent: String? = nil) -> ActionInvocation {
        var invocation = ActionInvocation(target: target.map { ActionTargetRef(kind: .machine, id: $0) }, arguments: arguments, origin: origin)
        invocation.callerAgentSession = agent
        return invocation
    }

    static func refusal(_ services: AppServices, _ invocation: ActionInvocation) throws -> String? {
        let invoke = try #require(services.registry.action(for: CloudStartSession.action)?.invoke, "cloudStartSession is not bound")
        return services.registry.capturingRefusal { invoke(invocation) }
    }

<<<<<<< ours
    /// A machine made for this start is its alone until the session starts: a failure that strands the start deletes
    /// it (hq#11835 row 8); a machine it found, or a failure whose Retry reuses the machine, is never deleted, and a
    /// delete that fails says how to delete it.
    @Test func aFailedStartDeletesTheMachineItMade() async throws {
        let services = Self.fixture().services
        let start = CloudStartSession(services: services)
        var deleted = 0
        func run(made: Bool, _ error: any Error, delete: @escaping @MainActor () async throws -> Void = {}) async -> (any Error)? {
            do {
                _ = try await start.releasing(made: made, name: "chat-1", id: "vm-chat-1", account: services.cloud.account, delete: { deleted += 1; try await delete() }) { () async throws -> Int in throw error }
                return nil
            } catch { return error }
        }
        let failure = ActionFailure(message: "claude did not start")
        #expect(await run(made: true, failure) as? ActionFailure == failure, "the start's own error goes on unchanged")
        #expect(deleted == 1, "a failed start left its new machine behind")
        _ = await run(made: false, failure)
        _ = await run(made: true, CancellationError())
        #expect(deleted == 1, "a found machine or a cancelled start's machine was deleted")
        let kept = await run(made: true, failure) { throw ActionFailure(message: "delete refused") } as? ActionFailure
        #expect(kept?.message.hasPrefix(failure.message) == true && kept?.message.contains("kill-machine --target machine:vm-chat-1") == true, "\(String(describing: kept))")
        // Production, 2026-11-28 (cmuxterm-hq#36372): the start's retry named the machine it had just deleted.
        let retry = ActionFailure(message: CloudStartSessionStrings.agentFailed("chat-1", id: "vm-chat-1", agent: "claude", reason: "timed out: identify (no reply within 10.0 seconds)"))
        let gone = await run(made: true, retry) as? ActionFailure
        #expect(gone?.message.hasPrefix("Machine `chat-1` started but its agent didn't (timed out: identify (no reply within 10.0 seconds)). Its new machine `chat-1` was deleted.") == true, "\(String(describing: gone))")
        #expect(gone?.message.contains("machine:vm-chat-1") == false)
    }

    /// A deleted machine's steps are cut at the first sentence naming it, in any language's punctuation.
    @Test func aDeletedMachinesStepsAreCut() throws {
        let deleted = { (message: String) in CloudStartSessionStrings.newMachineDeleted("chat-1", id: "vm-1", after: message) }
        let connect = try #require(deleted(CloudStartSessionStrings.notConnected("chat-1", id: "vm-1", agent: "codex")))
        #expect(connect.hasPrefix("Machine `chat-1` didn't connect, so no agent started there. Its new machine") && !connect.contains("vm-1"), "\(connect)")
        #expect(deleted("ก (x) เรียกใช้ `cmux cloud start-session --target machine:vm-1` อีกครั้ง")?.hasPrefix("ก (x) เรียกใช้ Its") == true)
        #expect(deleted("no steps here") == nil)
    }

    @Test func aTargetlessStartChecksTheResolvedMachinesComputerHold() async throws {
        let (services, session) = Self.fixture()
        session.machine.displayName = "cloud-chats"
        _ = try services.cloud.computerControl.perform(.takeOver, machine: session.machineID, byPerson: true)
        let invocation = Self.invocation(["agent": .string("claude")])
        let request = try CloudStartSession.request(invocation)
        #expect(request.machineID == nil && request.name == nil)

        services.cloud.setup.read = { .init(personal: [], organization: []) }
        services.cloud.setup.gateway = { [] }
        services.cloud.setup.loadCloudMachines = nil
        services.cloud.setup.claudeMachines = { [session.machine] }
        services.cloud.setup.readClaudeMachineLogin = { _ in false }
        let start = CloudStartSession(services: services)
        let context = AppActionContext(services: services)
        do {
            _ = try await start.run(request, invocation, context, account: services.cloud.account, byPerson: false)
            Issue.record("the automatic destination's hold was ignored")
        } catch let failure as ActionFailure {
            #expect(failure.message.hasPrefix("computer.human_has_control"))
            #expect(session.daemon.connection == nil)
        }

        _ = try services.cloud.computerControl.perform(.handBack, machine: session.machineID, byPerson: true)
        do {
            _ = try await start.run(request, invocation, context, account: services.cloud.account, byPerson: false)
            Issue.record("the signed-out fallback started without a connection")
        } catch let failure as ActionFailure {
            #expect(failure.message.contains("settings/cloud/claude?machine=\(session.machineID)"))
            #expect(failure.message.contains("`cmux cloud start-session --agent claude`"))
            #expect(session.daemon.connection == nil)
        }
    }

    @Test func aPlannedClaudeDestinationIsKeptWhileWaitingForSignIn() {
        let setup = CloudMachineRoute.NeedsClaudeLogin(machine: "vm_planned")
        #expect(setup.machine == "vm_planned")
        #expect(!CloudMoveCLI.StartChatPlan.strands(setup))
    }

    @Test func reportedRunnersRequireTheLiveCredentialCapability() {
        #expect(CloudMachineSession.confirmedCredentialHarnesses(identity: nil, subscription: false) == nil)
        var identity = DaemonIdentity(capabilities: [
            "agent-session-start-endpoint-harness:gemini", "agent-session-start-endpoint-harness:opencode",
        ], generation: "runner-test")
        #expect(CloudMachineSession.confirmedCredentialHarnesses(identity: identity, subscription: false) == nil)
        #expect(CloudMachineSession.confirmedCredentialHarnesses(identity: identity, subscription: true) == nil)
        identity.capabilities.append(AgentSessionAttachClient.startEndpointCredentialsCapability)
        #expect(CloudMachineSession.confirmedCredentialHarnesses(identity: identity, subscription: false) == nil)
        identity.capabilities.append(AgentSessionAttachClient.boundCredentialsCapability)
        #expect(CloudMachineSession.confirmedCredentialHarnesses(identity: identity, subscription: false) == ["gemini"])
        #expect(CloudMachineSession.confirmedCredentialHarnesses(identity: identity, subscription: true) == nil)
        identity.capabilities.append(AgentSessionAttachClient.startSubscriptionCredentialsCapability)
        #expect(CloudMachineSession.confirmedCredentialHarnesses(identity: identity, subscription: true) == ["gemini", "opencode"])
    }

=======
    /// A machine made for this start is its alone until the session starts: a failure that strands the start deletes
    /// it (hq#11835 row 8); a machine it found, or a failure whose Retry reuses the machine, is never deleted, and a
    /// delete that fails says how to delete it.
    @Test func aFailedStartDeletesTheMachineItMade() async throws {
        let services = Self.fixture().services
        let start = CloudStartSession(services: services)
        var deleted = 0
        func run(made: Bool, _ error: any Error, delete: @escaping @MainActor () async throws -> Void = {}) async -> (any Error)? {
            do {
                _ = try await start.releasing(made: made, name: "chat-1", id: "vm-chat-1", account: services.cloud.account, delete: { deleted += 1; try await delete() }) { () async throws -> Int in throw error }
                return nil
            } catch { return error }
        }
        let failure = ActionFailure(message: "claude did not start")
        #expect(await run(made: true, failure) as? ActionFailure == failure, "the start's own error goes on unchanged")
        #expect(deleted == 1, "a failed start left its new machine behind")
        _ = await run(made: false, failure)
        _ = await run(made: true, CancellationError())
        #expect(deleted == 1, "a found machine or a cancelled start's machine was deleted")
        let kept = await run(made: true, failure) { throw ActionFailure(message: "delete refused") } as? ActionFailure
        #expect(kept?.message.hasPrefix(failure.message) == true && kept?.message.contains("kill-machine --target machine:vm-chat-1") == true, "\(String(describing: kept))")
    }

    @Test func aTargetlessStartChecksTheResolvedMachinesComputerHold() async throws {
        let (services, session) = Self.fixture()
        session.machine.displayName = "cloud-chats"
        _ = try services.cloud.computerControl.perform(.takeOver, machine: session.machineID, byPerson: true)
        let invocation = Self.invocation(["agent": .string("claude")])
        let request = try CloudStartSession.request(invocation)
        #expect(request.machineID == nil && request.name == nil)

        services.cloud.setup.read = { .init(personal: [], organization: []) }
        services.cloud.setup.gateway = { [] }
        services.cloud.setup.loadCloudMachines = nil
        services.cloud.setup.claudeMachines = { [session.machine] }
        services.cloud.setup.readClaudeMachineLogin = { _ in false }
        let start = CloudStartSession(services: services)
        let context = AppActionContext(services: services)
        do {
            _ = try await start.run(request, invocation, context, account: services.cloud.account, byPerson: false)
            Issue.record("the automatic destination's hold was ignored")
        } catch let failure as ActionFailure {
            #expect(failure.message.hasPrefix("computer.human_has_control"))
            #expect(session.daemon.connection == nil)
        }

        _ = try services.cloud.computerControl.perform(.handBack, machine: session.machineID, byPerson: true)
        do {
            _ = try await start.run(request, invocation, context, account: services.cloud.account, byPerson: false)
            Issue.record("the signed-out fallback started without a connection")
        } catch let failure as ActionFailure {
            #expect(failure.message.contains("settings/cloud/claude?machine=\(session.machineID)"))
            #expect(failure.message.contains("`cmux cloud start-session --agent claude`"))
            #expect(session.daemon.connection == nil)
        }
    }

    @Test func aPlannedClaudeDestinationIsKeptWhileWaitingForSignIn() {
        let setup = CloudMachineRoute.NeedsClaudeLogin(machine: "vm_planned")
        #expect(setup.machine == "vm_planned")
        #expect(!CloudMoveCLI.StartChatPlan.strands(setup))
    }

    @Test func reportedRunnersRequireTheLiveCredentialCapability() {
        #expect(CloudMachineSession.confirmedCredentialHarnesses(identity: nil, subscription: false) == nil)
        var identity = DaemonIdentity(capabilities: [
            "agent-session-start-endpoint-harness:gemini", "agent-session-start-endpoint-harness:opencode",
        ], generation: "runner-test")
        #expect(CloudMachineSession.confirmedCredentialHarnesses(identity: identity, subscription: false) == nil)
        #expect(CloudMachineSession.confirmedCredentialHarnesses(identity: identity, subscription: true) == nil)
        identity.capabilities.append(AgentSessionAttachClient.startEndpointCredentialsCapability)
        #expect(CloudMachineSession.confirmedCredentialHarnesses(identity: identity, subscription: false) == nil)
        identity.capabilities.append(AgentSessionAttachClient.boundCredentialsCapability)
        #expect(CloudMachineSession.confirmedCredentialHarnesses(identity: identity, subscription: false) == ["gemini"])
        #expect(CloudMachineSession.confirmedCredentialHarnesses(identity: identity, subscription: true) == nil)
        identity.capabilities.append(AgentSessionAttachClient.startSubscriptionCredentialsCapability)
        #expect(CloudMachineSession.confirmedCredentialHarnesses(identity: identity, subscription: true) == ["gemini", "opencode"])
    }

>>>>>>> theirs
    @Test func itIsACLIVerbAndAnMCPToolThatWaitsForThePerson() throws {
        let descriptor = try #require(Self.fixture().services.registry.descriptor(for: CloudStartSession.action))
        let text = try #require(descriptor.description, "no description for cmux action describe and MCP")
        #expect(text.contains("--target machine:<id>") && text.contains("session_id") && text.count <= 600)
        #expect(descriptor.cliName == "cloud start-session")
        #expect(descriptor.cli)
        #expect(descriptor.surfacePlan.mcp?.isOffered == true)
        #expect(descriptor.waitsForPerson, "an agent's run waits for the person's Start on its card")
        #expect(descriptor.targets == [.machine])
    }

    // MARK: Arguments

    @Test func theRequestTakesTheTargetNameAgentAndFolder() throws {
        let request = try CloudStartSession.request(Self.invocation(target: "vm-a", ["agent": .string(" codex "), "name": .string(" dev "), "cwd": .string("/home/cmux/work/app")]))
        #expect(request == CloudStartSession.Request(machineID: "vm-a", name: "dev", agent: "codex", cwd: "/home/cmux/work/app"))
        let bare = try CloudStartSession.request(Self.invocation(["agent": .string("claude"), "name": .string(""), "cwd": .string("")]))
        #expect(bare == CloudStartSession.Request(machineID: nil, name: nil, agent: "claude", cwd: nil))
    }

    /// Leo, 2026-11-10: a Cloud chat runs the Claude model the person asked for. `--model` is part of the run,
    /// of the command asked again, and of the run's key, so a Haiku run never joins a Sonnet one.
    @Test func theRequestTakesTheModel() throws {
        let haiku = try CloudStartSession.request(Self.invocation(target: "m-1", ["agent": .string("claude"), "model": .string(" claude-haiku-5-5 ")]))
        #expect(haiku.model == "claude-haiku-5-5")
        #expect(haiku.command.contains(" --agent claude --model claude-haiku-5-5"))
        let sonnet = try CloudStartSession.request(Self.invocation(target: "m-1", ["agent": .string("claude"), "model": .string("claude-sonnet-5-5")]))
        #expect(CloudStartRunKey(haiku, caller: nil, account: []) != CloudStartRunKey(sonnet, caller: nil, account: []))
        let none = try CloudStartSession.request(Self.invocation(target: "m-1", ["agent": .string("claude"), "model": .string("")]))
        #expect(none.model == nil)
    }

    @Test(arguments: ["", "Claude Code", "-rf", "claude;rm", String(repeating: "a", count: 65)])
    func aBadAgentIsRefused(agent: String) {
        #expect(throws: ActionFailure(message: CloudStartSessionStrings.agentInvalid)) {
            try CloudStartSession.request(Self.invocation(["agent": .string(agent)]))
        }
    }

    /// A Cloud start moves no login and asks about none: the machine's agents use the Cloud service's model route.
    /// `cloud start-session` declares no login argument, a stray one changes nothing, and the
    /// command asked again carries none (red on a base that read `--login pass|machine|none`).
    @Test func aStartTakesNoLoginArgument() throws {
        let registry = Self.fixture().services.registry
        let descriptor = try #require(registry.descriptor(for: CloudStartSession.action))
        #expect(!descriptor.arguments.contains { $0.name == "login" }, "cloud start-session still takes a login")
        let plain = try CloudStartSession.request(Self.invocation(target: "m-1", ["agent": .string("claude")]))
        for stray in ["pass", "machine", "none", "yes"] {
            let asked = try CloudStartSession.request(Self.invocation(target: "m-1", ["agent": .string("claude"), "login": .string(stray)]))
            #expect(asked == plain, "--login \(stray) changed the request")
            #expect(!asked.command.contains("--login"))
        }
    }

    @Test(arguments: ["work", "~/work", "/a\u{7}b"])
    func aFolderThatIsNoAbsolutePathIsRefused(cwd: String) {
        #expect(throws: ActionFailure(message: CloudStartSessionStrings.cwdInvalid)) {
            try CloudStartSession.request(Self.invocation(["agent": .string("claude"), "cwd": .string(cwd)]))
        }
    }

    /// A terminal's or a script's start (the CLI `cmux cloud start-chat` runs `cloud start-session`)
    /// creates its machine as the person's would, never waiting on the "Create a Cloud machine?" card,
    /// unless the person turned `cloud.agentsStartWithoutAsking` off.
    @Test func aCLIStartCreatesWithoutTheCardUnlessThePersonTurnedAskingOn() async throws {
        func startsAsPerson(_ origin: ActionOrigin, delegated: Bool) -> Bool {
            let invocation = Self.invocation(["agent": .string("claude")], origin: origin)
            return CloudStartCore().startsAsPerson(byPerson: CloudHandlers.origin(of: invocation) == .user, delegated: delegated)
        }
        for origin in [ActionOrigin.cli, .script, .remote] {
            #expect(startsAsPerson(origin, delegated: true), "a \(origin) start would wait on the create card")
            #expect(!startsAsPerson(origin, delegated: false), "asking turned on, a \(origin) start still asks")
        }
        #expect(startsAsPerson(.user, delegated: false), "the person's own run never asks")
        // The create flow's own question (Leo, 2026-11-04: "just auto/bypass permissions by default").
        let services = Self.fixture().services
        #expect(services.settings?.cloudAgentsSkipAsking != false, "by default a CLI start would wait on the create card")
        try await Self.askingFirst(services)
        #expect(services.settings?.cloudAgentsSkipAsking == false, "asking turned on, a CLI start would not ask")
    }

    // MARK: Refusals before anything starts

    @Test func aScriptRunWithoutAMachineSaysHowToNameOne() throws {
        let services = Self.fixture().services
        let refusal = try Self.refusal(services, Self.invocation(["agent": .string("codex")]))
        #expect(refusal == CloudStartSessionStrings.needsMachine(agent: "codex"))
        #expect(refusal?.contains("cmux cloud start-session --target machine:<id> --agent codex") == true)
    }

    @Test func anAgentOutsideAChatIsRefusedBeforeAnyCard() async throws {
        let f = Self.fixture()
        try await Self.askingFirst(f.services)
        let refusal = try Self.refusal(f.services, Self.invocation(target: f.session.machineID, ["agent": .string("claude")], agent: "session-not-here"))
        let byID = CloudStartSession.Request(machineID: f.session.machineID, name: nil, agent: "claude", cwd: nil)
        #expect(refusal == CloudStartSessionStrings.notInChat(byID.asked(machine: f.session.machine.title)))
        #expect(refusal?.contains("`cmux cloud start-session --target machine:\(f.session.machineID) --agent claude`") == true)
        let mcp = try Self.refusal(f.services, Self.invocation(["agent": .string("claude"), "name": .string("my dev")], origin: .mcp))
        let byName = CloudStartSession.Request(machineID: nil, name: "my dev", agent: "claude", cwd: nil)
        #expect(mcp == CloudStartSessionStrings.notInChat(byName.asked(machine: "my dev")))
        #expect(mcp?.contains("`cmux cloud start-session --name 'my dev' --agent claude`") == true)
    }

    /// A nested run inside an MCP run is the agent's too: it asks, never starts.
    @Test func aNestedRunOfAnMCPRunIsAnAgentsRun() {
        let inner = ActionInvocation(target: ActionTargetRef(kind: .machine, id: "vm-a"), arguments: ["agent": .string("claude")])
        #expect(!CloudStartSession.isAgent(inner))
        ActionRunScope.$current.withValue(ActionRunScope(origin: .mcp, allowsViewChange: false)) {
            #expect(CloudStartSession.isAgent(inner))
        }
    }

<<<<<<< ours
    @Test func claudePreflightUsesTheSameReadyMachineForExplicitAndAutomaticStarts() async throws {
        let setup = CloudSetup(read: { .init(personal: [], organization: []) })
        setup.claudeMachines = { [CloudMachine(id: "vm_a"), CloudMachine(id: "vm_b", displayName: "B")] }
        setup.readClaudeMachineLogin = { $0 == "vm_b" }
        let first = CloudStartSession.Request(agent: "claude")
        let automatic = try await first.preflight(setup: setup, scheme: "cmux")
        #expect(automatic.machineID == "vm_b")
        var targeted = first
        targeted.machineID = "vm_b"
        #expect(try await targeted.preflight(setup: setup, scheme: "cmux") == targeted)
        targeted.machineID = "vm_a"
        #expect(try await targeted.preflight(setup: setup, scheme: "cmux") == targeted)
        var named = first
        named.name = "B"
        #expect(try await named.preflight(setup: setup, scheme: "cmux") == named)
        var refused = try #require(await setup.refusal(harness: "claude", model: nil))
        refused.localLogin = true
        #expect(targeted.setupRequired(refused, scheme: "cmux", machine: "vm_a").contains("cmux://settings/cloud/claude?machine=vm_a"))
        named.name = "new Claude"
        let namedSetup = named.setupRequired(refused, scheme: "cmux", machine: nil)
        #expect(namedSetup.contains("machineName=new%20Claude"))
        #expect(namedSetup.contains("--name 'new Claude'"))
        #expect(!namedSetup.contains("Cloud needs a Claude setup token"))
    }

    @Test func aNamedCLIStartUsesTheFreshListsMachineAfterPreflight() async throws {
        let now = ContinuousClock.now, account = Self.account
        var loadedAt = now - .seconds(60)
        var machines = [CloudMachine(id: "vm_a", displayName: "dev"), CloudMachine(id: "vm_b", displayName: "other")]
        let setup = CloudSetup(read: { .init(personal: [], organization: []) })
        setup.gateway = { ["claude"] }
        setup.claudeMachines = { machines }
        setup.readClaudeMachineLogin = { $0 == "vm_a" }
        let invocation = Self.invocation(["agent": .string("claude"), "name": .string("dev")])
        let request = try CloudStartSession.request(invocation)
        #expect(setup.claudeMachine(named: request.destinationName) == "vm_a")
        let preflight = try await request.preflight(setup: setup, scheme: "cmux")
        try #require(preflight.machineID == nil)
        #expect(preflight.name == "dev")
        let machine = try await preflight.freshNamedMachine(
            isFresh: { CloudListFreshness.isCurrent(loadedAt: loadedAt, loadedFor: account, account: account, now: now, within: CloudStartSession.listFresh) },
            refresh: {
                machines = [CloudMachine(id: "vm_a", displayName: "renamed"), CloudMachine(id: "vm_b", displayName: "dev")]
                loadedAt = now
            },
            check: {},
            find: { name in machines.first { $0.title == name } }
        )
        #expect(machine?.id == "vm_b")
    }

    @Test func anUnreadListNamesItsFailureInsteadOfGuessingAMachineExists() async throws {
        let request = CloudStartSession.Request(name: "lane-canary", agent: "claude")
        do {
            try await request.requireFreshNamedList(isFresh: { false }, refresh: {}, check: {}, failure: { "network timeout\n" })
            Issue.record("a list that never read must refuse")
        } catch let refusal as CloudStartSession.Request.Refusal {
            #expect(refusal.message.contains("network timeout"), "\(refusal.message)")
            #expect(!refusal.message.contains("may already exist"), "\(refusal.message)")
            #expect(refusal.message.contains("lane-canary"), "\(refusal.message)")
        }
        do {
            try await request.requireFreshNamedList(isFresh: { false }, refresh: {}, check: {}, failure: { "  " })
            Issue.record("a list that never read must refuse")
        } catch let refusal as CloudStartSession.Request.Refusal {
            #expect(refusal.message == CloudStartSessionStrings.listUnread(request.asked(machine: "lane-canary")))
        }
    }

    @Test func aNamedClaudeStartRefreshesBeforeRefusingMissingSetup() async throws {
        var machine = CloudMachine(id: "vm_b", displayName: "old-name")
        var fresh = false
        let setup = CloudSetup(read: { .init(personal: [], organization: []) })
        setup.claudeMachines = { [machine] }
        setup.readClaudeMachineLogin = { $0 == "vm_b" }
        let request = CloudStartSession.Request(name: "dev", agent: "claude")
        #expect(setup.claudeMachine(named: "dev") == nil)
        let preflight = try await request.preflight(setup: setup, scheme: "cmux", refreshNamed: {
            try await request.requireFreshNamedList(isFresh: { fresh }, refresh: {
                machine = CloudMachine(id: "vm_b", displayName: "dev")
                fresh = true
            }, check: {})
        })
        #expect(preflight == request)
        #expect(await preflight.launchReadiness(setup: setup, machine: "vm_b").choice == .claudeMachineLogin)
    }

    @Test func anAutomaticCLIStartOnlyPinsAReadyClaudeMachineForItsLogin() async throws {
        let setup = CloudSetup(read: { .init(personal: [], organization: []) })
        setup.claudeMachines = { [CloudMachine(id: "vm_a", displayName: "dev")] }
        setup.readClaudeMachineLogin = { $0 == "vm_a" }
        let request = CloudStartSession.Request(agent: "claude")
        setup.gateway = { ["claude"] }
        #expect(try await request.preflight(setup: setup, scheme: "cmux").machineID == nil)
        setup.gateway = { [] }
        #expect(try await request.preflight(setup: setup, scheme: "cmux").machineID == "vm_a")
    }

=======
    @Test func claudePreflightUsesTheSameReadyMachineForExplicitAndAutomaticStarts() async throws {
        let setup = CloudSetup(read: { .init(personal: [], organization: []) })
        setup.claudeMachines = { [CloudMachine(id: "vm_a"), CloudMachine(id: "vm_b", displayName: "B")] }
        setup.readClaudeMachineLogin = { $0 == "vm_b" }
        let first = CloudStartSession.Request(agent: "claude")
        let automatic = try await first.preflight(setup: setup, scheme: "cmux")
        #expect(automatic.machineID == "vm_b")
        var targeted = first
        targeted.machineID = "vm_b"
        #expect(try await targeted.preflight(setup: setup, scheme: "cmux") == targeted)
        targeted.machineID = "vm_a"
        #expect(try await targeted.preflight(setup: setup, scheme: "cmux") == targeted)
        var named = first
        named.name = "B"
        #expect(try await named.preflight(setup: setup, scheme: "cmux") == named)
        var refused = try #require(await setup.refusal(harness: "claude", model: nil))
        refused.localLogin = true
        #expect(targeted.setupRequired(refused, scheme: "cmux", machine: "vm_a").contains("cmux://settings/cloud/claude?machine=vm_a"))
        named.name = "new Claude"
        let namedSetup = named.setupRequired(refused, scheme: "cmux", machine: nil)
        #expect(namedSetup.contains("machineName=new%20Claude"))
        #expect(namedSetup.contains("--name 'new Claude'"))
        #expect(!namedSetup.contains("Cloud needs a Claude setup token"))
    }

    @Test func aNamedCLIStartUsesTheFreshListsMachineAfterPreflight() async throws {
        let now = ContinuousClock.now, account = Self.account
        var loadedAt = now - .seconds(60)
        var machines = [CloudMachine(id: "vm_a", displayName: "dev"), CloudMachine(id: "vm_b", displayName: "other")]
        let setup = CloudSetup(read: { .init(personal: [], organization: []) })
        setup.gateway = { ["claude"] }
        setup.claudeMachines = { machines }
        setup.readClaudeMachineLogin = { $0 == "vm_a" }
        let invocation = Self.invocation(["agent": .string("claude"), "name": .string("dev")])
        let request = try CloudStartSession.request(invocation)
        #expect(setup.claudeMachine(named: request.destinationName) == "vm_a")
        let preflight = try await request.preflight(setup: setup, scheme: "cmux")
        try #require(preflight.machineID == nil)
        #expect(preflight.name == "dev")
        let machine = try await preflight.freshNamedMachine(
            isFresh: { CloudListFreshness.isCurrent(loadedAt: loadedAt, loadedFor: account, account: account, now: now, within: CloudStartSession.listFresh) },
            refresh: {
                machines = [CloudMachine(id: "vm_a", displayName: "renamed"), CloudMachine(id: "vm_b", displayName: "dev")]
                loadedAt = now
            },
            check: {},
            find: { name in machines.first { $0.title == name } }
        )
        #expect(machine?.id == "vm_b")
    }

    @Test func aNamedClaudeStartRefreshesBeforeRefusingMissingSetup() async throws {
        var machine = CloudMachine(id: "vm_b", displayName: "old-name")
        var fresh = false
        let setup = CloudSetup(read: { .init(personal: [], organization: []) })
        setup.claudeMachines = { [machine] }
        setup.readClaudeMachineLogin = { $0 == "vm_b" }
        let request = CloudStartSession.Request(name: "dev", agent: "claude")
        #expect(setup.claudeMachine(named: "dev") == nil)
        let preflight = try await request.preflight(setup: setup, scheme: "cmux", refreshNamed: {
            try await request.requireFreshNamedList(isFresh: { fresh }, refresh: {
                machine = CloudMachine(id: "vm_b", displayName: "dev")
                fresh = true
            }, check: {})
        })
        #expect(preflight == request)
        #expect(await preflight.launchReadiness(setup: setup, machine: "vm_b").choice == .claudeMachineLogin)
    }

    @Test func anAutomaticCLIStartOnlyPinsAReadyClaudeMachineForItsLogin() async throws {
        let setup = CloudSetup(read: { .init(personal: [], organization: []) })
        setup.claudeMachines = { [CloudMachine(id: "vm_a", displayName: "dev")] }
        setup.readClaudeMachineLogin = { $0 == "vm_a" }
        let request = CloudStartSession.Request(agent: "claude")
        setup.gateway = { ["claude"] }
        #expect(try await request.preflight(setup: setup, scheme: "cmux").machineID == nil)
        setup.gateway = { [] }
        #expect(try await request.preflight(setup: setup, scheme: "cmux").machineID == "vm_a")
    }

>>>>>>> theirs
    @Test func theCommandToRunAgainKeepsEveryArgument() {
        #expect(CloudStartSession.Request(machineID: "vm-a", name: nil, agent: "codex", cwd: "/home/cmux/my work").command
                == "cmux cloud start-session --target machine:vm-a --agent codex --cwd '/home/cmux/my work'")
        #expect(CloudStartSession.Request(machineID: nil, name: "dev", agent: "claude", cwd: nil).command == "cmux cloud start-session --name dev --agent claude")
    }

    /// An agent in a chat on a Cloud machine (one this command started) asks in that chat too.
    @Test func anAgentInAChatOnACloudMachineIsFound() throws {
        let f = Self.fixture()
        var chat = TabSnapshot(surface: SurfaceID(rawValue: 7), kind: .conversation, cwd: nil)
        chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "registry:vm-x", session: "remote-session-1", harness: "claude"))
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [chat])])
        f.session.daemon.store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w", screens: [screen])]))
        let found = try #require(CloudStartSession.chat("remote-session-1", services: f.services), "the machine's chat was not found")
        #expect(found.agentSession?.session == "remote-session-1")
        #expect(CloudStartSession.chat("no-such-session", services: f.services) == nil)
    }

    /// An agent's run in a Cloud machine's chat shows its card there; a sign-out or team switch
    /// while it asks (``CloudService``'s account observer) refuses the run and clears the card.
    @Test func anAccountChangeWhileTheAgentsCardAsksRefusesAndClearsIt() async throws {
        let f = Self.fixture()
        try await Self.askingFirst(f.services)
        var chat = TabSnapshot(surface: SurfaceID(rawValue: 8), kind: .conversation, cwd: nil)
        chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "registry:\(f.session.machineID)", session: "asking-session", harness: "claude"))
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [chat])])
        f.session.daemon.store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w", screens: [screen])]))
        let asks = f.services.cloud.startSessionAsks
        let (shown, show) = AsyncStream<[AgentPaneToolCard]>.makeStream()
        defer { show.finish() }
        asks.present = { cards, _, _ in
            show.yield(cards)
            return true
        }
        let invoke = try #require(f.services.registry.action(for: CloudStartSession.action)?.invoke)
        let run = f.services.registry.capturingRun {
            invoke(Self.invocation(target: f.session.machineID, ["agent": .string("claude")], origin: .mcp, agent: "asking-session"))
        }
        let task = try #require(run.results.first, "start-session tracked no result")
        let asking = try #require(await Self.cards(shown) { !$0.isEmpty }, "the agent's card never showed")
        #expect(asking.first?.state == .ask)
        // The agent's run answers pending as soon as its card asks, naming the dialog that answers it.
        guard case .success(let pending) = await task.value else {
            Issue.record("the agent's run did not answer pending once its card asked")
            return
        }
        #expect(pending["pending"] == .bool(true) && pending["dialog_id"] != nil)
        // What the account observer does on a sign-out or team switch.
        f.services.cloud.startSessionRuns.forgetAll()
        f.services.cloud.startSessionAsks.endAll()
        #expect(await Self.cards(shown) { $0.isEmpty } != nil, "the agent's card stayed")
        #expect(f.services.cloud.startSessionAsks.waiting.isEmpty, "the ask still waits after its account ended")
        #expect(f.session.daemon.connection == nil, "nothing connected")
    }

    /// The first cards `shown` yields that `match` takes, or nil once the stream ends or 10 seconds
    /// pass: a run that fails before its card shows, or never clears it, fails instead of hanging.
    static func cards(_ shown: AsyncStream<[AgentPaneToolCard]>, _ match: @escaping @Sendable ([AgentPaneToolCard]) -> Bool) async -> [AgentPaneToolCard]? {
        // concurrency-allow: the test's ten-second bound on a card the run shows or clears
        await withTaskGroup(of: [AgentPaneToolCard]?.self) { group in
            group.addTask {
                for await cards in shown where match(cards) { return cards }
                return nil
            }
            group.addTask {
                // wakeup-allow: one-shot ten-second test deadline
                try? await Task.sleep(for: .seconds(10))
                return nil
            }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
    }

    /// The person closing the new chat's tab before the store answered is not an account change:
    /// the refusal says the tab closed and gives the command. A run that was cancelled stays so.
    @Test func closingTheNewTabAfterStartSaysSoAndGivesTheCommand() async throws {
        let closed = AgentTabPending(key: "provisional", surface: SurfaceID(rawValue: 9))
        // What the store's creation throws once the person closed the provisional tab.
        closed.result = Task { throw CancellationError() }
        do {
            _ = try await CloudStartSession.created(closed, name: "devbox", id: "vm-devbox", agent: "codex")
            Issue.record("a closed tab started")
        } catch let refusal as CloudStartSession.AccountChanged {
            #expect(refusal.failure.message == CloudStartSessionStrings.tabClosed("devbox", id: "vm-devbox", agent: "codex"))
            #expect(refusal.failure.message.contains("`cmux cloud start-session --target machine:vm-devbox --agent codex`"))
            #expect(refusal.failure.message != CloudStartSessionStrings.accountChanged(CloudStartSession.Request(machineID: "vm-devbox", name: nil, agent: "codex", cwd: nil).asked(machine: "devbox")))
        }
        let cancelled = Task { @MainActor () -> (any Error)? in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await CloudStartSession.created(closed, name: "devbox", id: "vm-devbox", agent: "codex")
                return nil
            } catch {
                return error
            }
        }
        let error = await cancelled.value
        #expect(error is CancellationError, "a cancelled run's error: \(String(describing: error))")
    }

    /// Closing the tab while its start is going on (the store cancels that start) says the tab
    /// closed; an ended account says so; the run's own cancellation stays one.
    @Test func closingTheTabDuringTheStartSaysSo() async throws {
        let asked = CloudStartSession.Request(machineID: "vm-devbox", name: nil, agent: "codex", cwd: nil).asked(machine: "devbox")
        let closed: () async throws -> AgentTabRemoteStart.Started = { throw CancellationError() }
        func refusal(now: [String?], _ start: () async throws -> AgentTabRemoteStart.Started) async -> String? {
            do {
                _ = try await CloudStartSession.starting(name: "devbox", id: "vm-devbox", agent: "codex", account: Self.account, now: { now }, asked: asked, start)
                return nil
            } catch let refusal as CloudStartSession.AccountChanged {
                return refusal.failure.message
            } catch {
                return "\(error)"
            }
        }
        #expect(await refusal(now: Self.account, closed) == CloudStartSessionStrings.tabClosed("devbox", id: "vm-devbox", agent: "codex"))
        #expect(await refusal(now: ["user-1", "team-2"], closed) == CloudStartSessionStrings.accountChanged(asked))
        let started = try await CloudStartSession.starting(name: "devbox", id: "vm-devbox", agent: "codex", account: Self.account, now: { Self.account }, asked: asked) {
            AgentTabRemoteStart.Started(surface: 2, session: "s-2")
        }
        #expect(started == AgentTabRemoteStart.Started(surface: 2, session: "s-2"))
        let cancelled = Task { @MainActor () -> (any Error)? in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await CloudStartSession.starting(name: "devbox", id: "vm-devbox", agent: "codex", account: Self.account, now: { Self.account }, asked: asked, closed)
                return nil
            } catch {
                return error
            }
        }
        let error = await cancelled.value
        #expect(error is CancellationError, "a cancelled run's start: \(String(describing: error))")
    }

    /// What a keyed start did on the machine, in order.
    nonisolated final class StartSteps: Sendable {
        let steps = Mutex([String]())
        func note(_ step: String) { steps.withLock { $0.append(step) } }
        var all: [String] { steps.withLock { $0 } }
    }

    /// A new chat's host on a machine whose first keyed try is refused as safe to restart.
    static func keyedHost(_ steps: StartSteps, servesKeyedReason: Bool) -> AgentTabRemoteHost {
        let approvals = AgentPaneRemoteApprovals(machineID: "vm-keyed-\(UUID().uuidString.prefix(8))", label: "devbox", restart: { nil }, prepare: { _ in
            steps.note("prepare")
            return true
        })
        var host = AgentTabRemoteHost(surface: 1, session: nil, machine: "devbox", hostID: "devbox", endpoint: { throw CancellationError() },
                                      servesKeyedReason: servesKeyedReason, approvals: approvals)
        host.start = { _, _, _, key in
            steps.note(key == nil ? "start" : "start keyed")
            if key != nil { throw AgentRemoteStartRefusal(code: AgentSessionAttachError.needsKeyedStart, machine: "devbox", keyedRestartSafe: true) }
            return AgentTabRemoteStart.Started(surface: 1, session: "s-1")
        }
        return host
    }

    /// A fresh Cloud machine whose image baked a cmux-tui from before cmux#29107 refuses its creator's
    /// first chat (`team_vm_blocked`): the start updates the machine to the app's build and tries once
    /// more. A chat with no folder on a machine whose cmux-tui predates no-folder starts (`folder_needed`)
    /// does the same, so it starts in `~/chats/<id>` with nothing to pick (Leo, 2026-11-05: "it should be
    /// allowed to not pick a folder"). With no update (`updateMachine` answers false, or none is wired), or
    /// for a refusal an older daemon does not explain, the refusal stands and no second start runs.
    @Test(arguments: [AgentSessionAttachError.teamMachine, "agent_session.host_unverified", AgentRemoteStartRefusal.folderNeededCode])
    func aStartAnOlderDaemonRefusedUpdatesTheMachineAndStartsOnceMore(code: String) async throws {
        func host(_ steps: StartSteps, refusal: String, updates: Bool?) -> AgentTabRemoteHost {
            var host = AgentTabRemoteHost(surface: 1, session: nil, machine: "devbox", hostID: "devbox", endpoint: { throw CancellationError() })
            let updated = Mutex(false)
            host.start = { _, _, _, _ in
                steps.note("start")
                if !updated.withLock({ $0 }) { throw AgentRemoteStartRefusal(code: refusal, machine: "devbox") }
                return AgentTabRemoteStart.Started(surface: 1, session: "s-1")
            }
            if let updates {
                host.updateMachine = {
                    steps.note("update")
                    updated.withLock { $0 = updates }
                    return updates
                }
            }
            return host
        }
        let through = StartSteps()
        let started = try await host(through, refusal: code, updates: true).startNow(cwd: nil, harness: "claude") { through.note("proceed") }
        #expect(started == AgentTabRemoteStart.Started(surface: 1, session: "s-1"))
        #expect(through.all == ["proceed", "start", "update", "proceed", "start"], "\(through.all)")

        for (refusal, updates) in [(code, false), (code, nil), ("agent_session.limit", true)] as [(String, Bool?)] {
            let steps = StartSteps()
            await #expect(throws: AgentRemoteStartRefusal(code: refusal, machine: "devbox")) {
                try await host(steps, refusal: refusal, updates: updates).startNow(cwd: nil, harness: "claude") {}
            }
            let expected = refusal == code && updates != nil ? ["start", "update"] : ["start"]
            #expect(steps.all == expected, "\(refusal) \(String(describing: updates)): \(steps.all)")
        }
    }

    /// A sign-out or team switch during a keyed start stops it before the next restart or start
    /// try on that machine; a start that goes through is reported as it is.
    @Test(arguments: [false, true])
    func anAccountChangeStopsAKeyedStartBeforeItsNextStep(servesKeyedReason: Bool) async throws {
        let asked = Self.asked
        // Signed out before anything ran: nothing runs on the machine.
        let before = StartSteps()
        await #expect(throws: CloudStartSession.AccountChanged.self) {
            try await Self.keyedHost(before, servesKeyedReason: servesKeyedReason).startNow(cwd: nil, harness: "claude") { @MainActor in
                try CloudStartSession.check(Self.account, now: [nil, nil], asked)
            }
        }
        #expect(before.all.isEmpty, "\(before.all)")
        // Signed out once the first step ran: the next restart or start never runs.
        let after = StartSteps()
        await #expect(throws: CancellationError.self) {
            try await Self.keyedHost(after, servesKeyedReason: servesKeyedReason).startNow(cwd: nil, harness: "claude") {
                if !after.all.isEmpty { throw CancellationError() }
            }
        }
        #expect(after.all == [servesKeyedReason ? "start keyed" : "prepare"], "\(after.all)")
        // The same account throughout: the restart and the start run, and the start is the answer.
        let through = StartSteps()
        let started = try await Self.keyedHost(through, servesKeyedReason: servesKeyedReason).startNow(cwd: nil, harness: "claude") {}
        #expect(started == AgentTabRemoteStart.Started(surface: 1, session: "s-1"))
        #expect(through.all == (servesKeyedReason ? ["start keyed", "prepare", "start"] : ["prepare", "start"]), "\(through.all)")
    }

    @Test func aRunStillStartingAnswersPendingWithWhatToRunNext() async throws {
        let request = CloudStartSession.Request(machineID: "vm-a", name: nil, agent: "claude", cwd: nil)
        let pending = CloudStartSession.pending(request, Self.fixture().services)
        #expect(pending["pending"] == .bool(true))
        #expect(pending["machine_id"] == .string("vm-a"))
        #expect(pending["text"] == .string(CloudStartSessionStrings.stillStarting(request.asked(machine: "vm-a"))))
        guard case .string(let text)? = pending["text"] else { Issue.record("pending has no text"); return }
        #expect(text.contains("`cmux cloud start-session --target machine:vm-a --agent claude`"))
        // Through the race: the caller's wait ends before the run.
        let runs = CloudStartSessionRuns()
        runs.sleep = { _ in }
        let (gate, open) = AsyncStream<Void>.makeStream()
        defer { open.finish() }
        let answered = try await runs.answer(CloudStartSessionRuns.Key(request, caller: nil, account: Self.account), within: CloudStartSession.answerWithin, pending: pending,
                                             forgotten: CloudStartSession.forgotten(request, Self.fixture().services)) {
            for await _ in gate { break }
            return ["session_id": .string("s")]
        }
        #expect(answered["pending"] == .bool(true) && answered["session_id"] == nil)
    }

    // MARK: Failures name the machine and the agent, and give the next command

    @Test func aRefusedStartSaysTheMachineIsUpAndWhatToRun() {
        let refused = AgentRemoteStartRefusal(code: "agent_session.acpmux_unavailable", machine: "devbox-3")
        let message = CloudStartSession.startFailure(refused, name: "devbox-3", id: "vm-devbox3", agent: "codex")
        #expect(message.hasPrefix("Machine `devbox-3` started but its agent didn't ("))
        #expect(message.contains("cmux cloud start-session --target machine:vm-devbox3 --agent codex"))
        #expect(!message.contains(".)"), "the reason's own period sits inside the parentheses: \(message)")
    }

    /// hq#11225 (Leo 2026-11-15: "so does cloud work? ... and other harnesses/etc too?"): a new Cloud machine whose
    /// Cursor, Gemini or Grok is not signed in said "started but its agent didn't (agent_session.refused)". It names the
    /// agent and what to do, never the code.
    @Test func aStartWhoseAgentIsNotSignedInNamesTheAgent() {
        let refused = AgentRemoteStartRefusal(code: "agent_session.sign_in_required", machine: "devbox-3", agentName: "Cursor")
        let message = CloudStartSession.startFailure(refused, name: "devbox-3", id: "vm-devbox3", agent: "cursor")
        #expect(message.contains("Cursor isn't signed in on that machine"), "\(message)")
        #expect(message.contains("cmux cloud start-session --target machine:vm-devbox3 --agent cursor"))
        #expect(!message.contains("agent_session") && !message.contains("its agent didn't"), "\(message)")
        let expired = AgentRemoteStartRefusal(code: "agent_session.sign_in_required", machine: "devbox-3", agentName: "Grok", signInExpired: true)
        #expect(CloudStartSession.startFailure(expired, name: "devbox-3", id: "vm-devbox3", agent: "grok").contains("Grok's sign-in expired"))
        // No harness in the refusal: the agent asked for, by name.
        let unnamed = AgentRemoteStartRefusal(code: "agent_session.sign_in_required", machine: "devbox-3")
        #expect(CloudStartSession.startFailure(unnamed, name: "devbox-3", id: "vm-devbox3", agent: "gemini").contains("Gemini CLI isn't signed in"))
        #expect(refused.userMessage == "Cursor isn't signed in on devbox-3. Sign it in there, then start the chat again.")
        #expect(refused.pageFacts == ["reason": "agent.sign_in_required", "errorKind": "auth.signed_out"])
        #expect(expired.pageFacts["errorKind"] == "auth.expired")
    }

    /// hq#11225: a Cloud start of an agent the machine lacks (pi without its adapter) or of the cmux router (no local
    /// router on a Cloud machine) said "<machine> refused to start the agent chat (agent_session.harness_missing)". Each
    /// names the agent from the refusal's `data.harness` and the cause, never the code.
    @Test func aStartOfAMissingAgentOrAnUnservedRouteNamesTheCause() {
        func refusal(_ code: String, _ data: [String: CmuxNextDaemon.JSONValue]) -> AgentRemoteStartRefusal {
            AgentRemoteStartRefusal.refused(AgentSessionAttachError(code: code, message: "x", details: .object(data)), code: code,
                                            machine: "devbox-3", folder: nil, harness: "claude", name: \String.chiefHarnessName)
        }
        let missing = refusal("agent_session.harness_missing", ["reason": .string("agent.not_installed"), "harness": .string("pi")])
        #expect(missing.agentName == "pi".chiefHarnessName)
        #expect(missing.userMessage == "\("pi".chiefHarnessName) isn't installed on devbox-3. Install it there or pick another agent, then start the chat again.")
        let cli = CloudStartSession.startFailure(missing, name: "devbox-3", id: "vm-devbox3", agent: "pi")
        #expect(cli.contains("isn't installed on that machine") && !cli.contains("agent_session"), "\(cli)")
        // No harness in `data`: never the one asked for (the refusal names what the machine lacks).
        let unnamed = refusal("agent_session.harness_missing", ["reason": .string("agent.not_installed")])
        #expect(unnamed.userMessage.hasPrefix("This agent isn't installed on devbox-3."), "\(unnamed.userMessage)")

        let router = refusal("agent_session.route_unavailable", ["reason": .string("route.unavailable"), "harness": .string("cmux")])
        #expect(router.userMessage == "The cmux router isn't available on devbox-3. Pick another agent, or start the chat again later.")
        let routerCLI = CloudStartSession.startFailure(router, name: "devbox-3", id: "vm-devbox3", agent: "cmux")
        #expect(routerCLI.contains("the cmux router isn't available on that machine") && !routerCLI.contains("agent_session"), "\(routerCLI)")
        let route = refusal("agent_session.route_unavailable", ["reason": .string("route.not_found"), "harness": .string("cursor")])
        #expect(route.userMessage.hasPrefix("\("cursor".chiefHarnessName)'s model route isn't available on devbox-3."), "\(route.userMessage)")
    }

    /// The Cloud carrier drill (cmuxterm-hq run 43973035740): the machine refused the start with acpmux's reason in
    /// `data.reason`, and the CLI said only "refused to start the agent chat (agent_session.refused)". The machine's
    /// reason code goes with the code; prose in its place never does.
    @Test func aGenericRefusalCarriesTheMachinesReason() {
        func refusal(_ data: [String: CmuxNextDaemon.JSONValue]) -> AgentRemoteStartRefusal {
            AgentRemoteStartRefusal.refused(AgentSessionAttachError(code: "agent_session.refused", message: "acpmux refused the request (permission.denied)",
                                                                    details: .object(data)),
                                            code: "agent_session.refused", machine: "devbox-3", folder: nil, harness: "carrier-drill", name: \String.chiefHarnessName)
        }
        let refused = refusal(["reason": .string("permission.denied")])
        #expect(refused.userMessage == "devbox-3 refused to start the agent chat (agent_session.refused: permission.denied).")
        let cli = CloudStartSession.startFailure(refused, name: "devbox-3", id: "vm-devbox3", agent: "carrier-drill")
        #expect(cli.contains("permission.denied"), "\(cli)")
        #expect(refusal(["reason": .string("some prose, not a code")]).userMessage == "devbox-3 refused to start the agent chat (agent_session.refused).")
    }

    @Test func aTeamStartExplainsWhyClaudeSettingsWithACredentialWereRefused() {
        let refused = AgentRemoteStartRefusal(code: "agent_session.refused", machine: "devbox-3", reason: "route.settings_secret")
        let message = CloudStartSession.startFailure(refused, name: "devbox-3", id: "vm-devbox3", agent: "claude")
        #expect(message == CloudStartSessionStrings.claudeSettingsSecret)
    }

    @Test(arguments: [AgentRemoteStartRefusal.folderNeededCode, "agent_session.home_unconfirmed", "agent_session.above_home"])
    func aStartWithNoFolderSaysToPassOne(code: String) {
        let message = CloudStartSession.startFailure(AgentRemoteStartRefusal(code: code, machine: "devbox-3"), name: "devbox-3", id: "vm-devbox3", agent: "claude")
        #expect(message == CloudStartSessionStrings.needsFolder("devbox-3", id: "vm-devbox3", agent: "claude"))
        #expect(message.contains("--cwd"))
    }

    // MARK: A folder this Mac does not trust

    /// Live journey (2026-11-10): `cmux chat --on vm:new --from-folder` from a folder this Mac had never trusted leased a
    /// machine, copied the folder and only then failed "… is not a trusted folder on chat-…. Trust it on that machine".
    /// The copy is trusted there only when this Mac trusts the folder, so the cause and the fix are on this Mac: the
    /// start is refused before any machine (`link start-chat trust`), and a refusal after one says the same.
    @Test(arguments: ["unknown", "untrusted"])
    func aFolderThisMacDoesNotTrustIsRefusedWithTheFixHere(level: String) throws {
        let message = try #require(AgentRemoteStartRefusal.untrustedSource(level: level, folder: "/Users/me/my project")?.userMessage)
        #expect(message.hasPrefix("This Mac doesn't trust /Users/me/my project,"), "\(message)")
        #expect(message.contains("`cmux setup trust '/Users/me/my project'`"), "\(message)")
        #expect(!message.contains("that machine"), "the cause is on this Mac: \(message)")
    }

    /// A trusted folder goes on, and so does one whose trust could not be read (the copy then reads it again, as before).
    @Test func aTrustedOrUnreadFolderGoesOn() {
        #expect(AgentRemoteStartRefusal.untrustedSource(level: "trusted", folder: "/w/paint") == nil)
        #expect(AgentRemoteStartRefusal.untrustedSource(level: nil, folder: "/w/paint") == nil)
    }

    /// The check before any machine runs the folder's own check first (its refusal in the run's words), and with no
    /// `cmux` binary or acpmux home to read trust from, lets the start go on.
    @Test func theSourceCheckRefusesTheFolderFirstAndGoesOnWithoutTrustToRead() async throws {
        let setup = CloudMoveSetup()
        let gone = "/nonexistent-\(UUID().uuidString)"
        let missing = await setup.refusedSource(gone, home: NSHomeDirectory(), acpmuxHome: "/h") { _ in "folder refused" }
        #expect(missing == "folder refused")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("trust-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(await setup.refusedSource(folder.path, home: NSHomeDirectory(), acpmuxHome: nil) { _ in "folder refused" } == nil)
    }

    /// The machine's refusal of an untrusted copy of a folder this Mac does not trust names this Mac; the same refusal of
    /// a folder that is no copy (`--cwd` on the machine) keeps the machine's own words.
    @Test func aRefusedCopyNamesThisMacNotThatMachine() throws {
        let refused = AgentRemoteStartRefusal(code: "agent_session.untrusted_folder", machine: "chat-6fe5", folder: "/home/cmux/work/chats/k/a/paint-9a62e5")
        let copied = try #require(AgentRemoteStartRefusal.untrustedCopy(refused, of: "/Users/me/paint")?.userMessage)
        #expect(copied == AgentRemoteStartRefusal.untrustedSource(folder: "/Users/me/paint").userMessage)
        #expect(copied.contains("cmux setup trust /Users/me/paint") && !copied.contains("that machine"), "\(copied)")
        #expect(AgentRemoteStartRefusal.untrustedCopy(refused, of: nil) == nil)
        #expect(AgentRemoteStartRefusal.untrustedCopy(AgentRemoteStartRefusal(code: "agent_session.limit", machine: "m"), of: "/Users/me/paint") == nil)
        let onMachine = CloudStartSession.startFailure(refused, name: "chat-6fe5", id: "vm-6fe5", agent: "codex")
        #expect(onMachine.contains("Trust it on that machine"), "\(onMachine)")
    }

    @Test func everyHintNamesAVerbTheCLIOffers() {
        let services = Self.fixture().services
        let messages = [
            CloudStartSessionStrings.needsMachine(agent: "claude"), CloudStartSessionStrings.noSuchMachine(id: "vm-x", agent: "claude"),
            CloudStartSessionStrings.agentInvalid, CloudStartSessionStrings.cwdInvalid, CloudStartSessionStrings.stillStarting(Self.asked),
            CloudStartSessionStrings.listUnread(Self.asked), CloudStartSessionStrings.listFailed(Self.asked, reason: "x"),
            CloudStartSessionStrings.createFailed("dev", quoted: "dev", agent: "claude", reason: "x"), CloudStartSessionStrings.notConnected("dev", id: "vm-x", agent: "claude"),
            CloudStartSessionStrings.agentFailed("dev", id: "vm-x", agent: "claude", reason: "x"), CloudStartSessionStrings.needsFolder("dev", id: "vm-x", agent: "claude"),
            CloudStartSessionStrings.agentSignedOut("dev", id: "vm-x", agent: "cursor", agentName: "Cursor", expired: false),
            CloudStartSessionStrings.agentSignedOut("dev", id: "vm-x", agent: "grok", agentName: "Grok", expired: true),
            CloudStartSessionStrings.notInChat(Self.asked), CloudStartSessionStrings.noPage(Self.asked), CloudStartSessionStrings.askOpen(Self.asked),
            CloudStartSessionStrings.declined(Self.asked), CloudStartSessionStrings.expired(Self.asked),
        ]
        let offered = Set(services.registry.descriptors.filter(\.cli).map(\.cliName))
        for message in messages {
            let verbs = message.components(separatedBy: "`cmux ").dropFirst().map { $0.split(separator: " ").prefix(2).joined(separator: " ") }
            #expect(!verbs.isEmpty, "no command in: \(message)")
            for verb in verbs { #expect(offered.contains(verb.trimmingCharacters(in: CharacterSet(charactersIn: "`,.;:"))), "\(verb) is not a CLI verb") }
        }
    }

    // MARK: A machine that can't be created

    /// With no machine list read (no Cloud sign-in), `--name` refuses rather than make a second
    /// machine of a name that may exist, and says what to check and run.
    @Test func aNameWithAnUnreadMachineListCreatesNothingAndSaysWhatToCheck() async throws {
        let services = Self.fixture().services
        let name = "fresh-\(UUID().uuidString.prefix(6).lowercased())"
        let invoke = try #require(services.registry.action(for: CloudStartSession.action)?.invoke)
        let run = services.registry.capturingRun { invoke(Self.invocation(["agent": .string("claude"), "name": .string(name)])) }
        let task = try #require(run.results.first, "start-session tracked no result")
        guard case .failure(let failure) = await task.value else {
            Issue.record("a --name run with no machine list went through")
            return
        }
        #expect(failure.message.hasPrefix("Couldn't read your Cloud machines, so claude didn't start: a machine named \(name) may already exist."), "\(failure.message)")
        #expect(failure.message.contains("`cmux cloud list-machines`"))
        #expect(failure.message.contains("`cmux cloud start-session --name \(name) --agent claude`"))
        #expect(!services.machines.cloud.contains { $0.machine.title == name })
    }

    /// `cmux chat --on vm:new --harness codex` on a Mac whose only Codex sign-in is the CLI's (`codex-login`, which
    /// serves no Cloud chat, model-connections.md Revision 2) and no team key: the composer shows Set up Cloud, and
    /// the run now refuses the same way before any machine, instead of starting one whose first turn fails on
    /// "Missing environment variable: `OPENAI_API_KEY`". A Cloud-serving ChatGPT connection goes on past it.
    @Test func aRunWithNothingServingItsAgentInCloudTakesNoMachineAndSaysWhereToConnect() async throws {
        let services = Self.fixture().services
        let name = "codex-\(UUID().uuidString.prefix(6).lowercased())"
        let cliLogin = CloudSetup.Connection(id: "codex-login", families: ["codex"], servesCloud: false)
        services.cloud.setup.read = { CloudSetup.Snapshot(personal: [cliLogin], organization: []) }
        let invoke = try #require(services.registry.action(for: CloudStartSession.action)?.invoke)
        let refused = services.registry.capturingRun { invoke(Self.invocation(["agent": .string("codex"), "name": .string(name)])) }
        guard case .failure(let failure) = await (try #require(refused.results.first, "start-session tracked no result")).value else {
            Issue.record("a run with nothing serving codex in Cloud went on")
            return
        }
        let request = CloudStartSession.Request(machineID: nil, name: name, agent: "codex", cwd: nil)
        let link = "\(services.linkScheme)://settings/cloud/chatgpt"
        #expect(failure.message == CloudStartSessionStrings.setupRequired(agent: "codex", family: "codex", localLogin: true, link: link, command: request.command), "\(failure.message)")
        // The Codex login on this Mac is named as Mac-only, and the refusal opens the exact Settings > Cloud row.
        #expect(failure.message.hasPrefix("Your Codex login on this Mac works only on this Mac;"), "\(failure.message)")
        #expect(failure.message.contains("`cmux link open --url \(link)`") && failure.message.contains("`cmux cloud start-session --name \(name) --agent codex`"))
        #expect(!services.machines.cloud.contains { $0.machine.title == name })
        // A ChatGPT connection that serves Cloud passes the gate (the unread machine list refuses next).
        services.cloud.setup.read = { CloudSetup.Snapshot(personal: [cliLogin, CloudSetup.Connection(id: "chatgpt-plan-1", families: ["codex"])], organization: []) }
        let served = services.registry.capturingRun { invoke(Self.invocation(["agent": .string("codex"), "name": .string(name + "-plan")])) }
        guard case .failure(let next) = await (try #require(served.results.first, "start-session tracked no result")).value else { return }
        #expect(next.message != failure.message && next.message.hasPrefix("Couldn't read your Cloud machines"), "\(next.message)")
    }

    /// A run asked in one account stops before its next step once another is signed in: the
    /// refusal says so and gives the command, and nothing is created.
    @Test func aRunAskedInAnotherAccountStartsNothing() async throws {
        let services = Self.fixture().services
        let name = "team-\(UUID().uuidString.prefix(6).lowercased())"
        let request = CloudStartSession.Request(machineID: nil, name: name, agent: "claude", cwd: nil)
        let asked = ["user-1", "team-A"] as [String?]
        #expect(asked != services.cloud.account)
        do {
            _ = try await CloudStartSession(services: services).run(request, Self.invocation(["agent": .string("claude"), "name": .string(name)]),
                                                                    AppActionContext(services: services), account: asked, byPerson: false)
            Issue.record("a run asked in another account went on")
        } catch let failure as ActionFailure {
            #expect(failure.message == CloudStartSessionStrings.accountChanged(request.asked(machine: name)))
            #expect(failure.message.contains("`cmux cloud start-session --name \(name) --agent claude`"))
        }
        #expect(!services.machines.cloud.contains { $0.machine.title == name })
    }

    /// A machine in the store whose account's list isn't the one read now (after a team switch,
    /// the previous team's machines stay until that list lands) is never a target.
    @Test func aTargetOutsideTheListOfTheAccountSignedInNowStartsNothing() async throws {
        let f = Self.fixture()
        #expect(!f.services.cloud.hasLoadedCurrentMachines)
        let invoke = try #require(f.services.registry.action(for: CloudStartSession.action)?.invoke)
        let run = f.services.registry.capturingRun { invoke(Self.invocation(target: f.session.machineID, ["agent": .string("claude")])) }
        let task = try #require(run.results.first, "start-session tracked no result")
        guard case .failure(let failure) = await task.value else {
            Issue.record("a target outside this account's list went on")
            return
        }
        let request = CloudStartSession.Request(machineID: f.session.machineID, name: nil, agent: "claude", cwd: nil)
        #expect(failure.message == CloudStartSessionStrings.targetUnread(request.asked(machine: f.session.machineID)))
        #expect(failure.message.contains("`cmux cloud start-session --target machine:\(f.session.machineID) --agent claude`"))
        #expect(f.session.daemon.connection == nil, "nothing connected")
    }

    @Test func theAccountCheckRefusesAChangeAndStopsACancelledRun() async throws {
        let asked = Self.asked
        #expect(throws: Never.self) { try CloudStartSession.checked(Self.account, now: Self.account, asked) }
        #expect(throws: CloudStartSession.AccountChanged.self) { try CloudStartSession.check(Self.account, now: ["user-1", "team-2"], asked) }
        #expect(throws: ActionFailure.self) { try CloudStartSession.checked(Self.account, now: [nil, nil], asked) }
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return Result { try CloudStartSession.checked(Self.account, now: Self.account, asked) }
        }
        guard case .failure(let error) = await cancelled.value else { Issue.record("a cancelled run went on"); return }
        #expect(error is CancellationError)
    }

    /// A step that failed while the run was cancelled or its account ended says that, never that
    /// the step itself failed (a machine that didn't connect, an agent that didn't start).
    @Test func aStepFailureAfterCancellationOrAnAccountChangeSaysSo() async throws {
        let asked = Self.asked, step = CloudStartSessionStrings.notConnected("dev", id: "vm-x", agent: "claude")
        #expect(throws: ActionFailure(message: step)) { try CloudStartSession.failed(Self.account, now: Self.account, asked, step) }
        #expect(throws: ActionFailure(message: CloudStartSessionStrings.accountChanged(asked))) {
            try CloudStartSession.failed(Self.account, now: ["user-1", "team-2"], asked, step)
        }
        let cancelled = Task { @MainActor () -> (any Error)? in
            withUnsafeCurrentTask { $0?.cancel() }
            do { try CloudStartSession.failed(Self.account, now: Self.account, asked, step) } catch { return error }
        }
        let error = await cancelled.value
        #expect(error is CancellationError, "a cancelled run's step failure: \(String(describing: error))")
    }

    /// `--name` takes or creates only from a list the server answered just now for this account.
    @Test func onlyAFreshListOfThisAccountIsCurrent() {
        let now = ContinuousClock.now
        let account = Self.account
        #expect(CloudListFreshness.isCurrent(loadedAt: now - .seconds(5), loadedFor: account, account: account, now: now, within: CloudStartSession.listFresh))
        // A failed or superseded refresh leaves the last landing time: an old list is not current.
        #expect(!CloudListFreshness.isCurrent(loadedAt: now - .seconds(60), loadedFor: account, account: account, now: now, within: CloudStartSession.listFresh))
        // Never loaded, or dropped at a sign-out.
        #expect(!CloudListFreshness.isCurrent(loadedAt: nil, loadedFor: account, account: account, now: now, within: CloudStartSession.listFresh))
        // A team switch keeps the user: the previous team's list is not this team's.
        #expect(!CloudListFreshness.isCurrent(loadedAt: now, loadedFor: ["user-1", "team-0"], account: account, now: now, within: CloudStartSession.listFresh))
    }

    @Test func theRetryCommandKeepsTheNameOneShellWord() {
        #expect(CloudStartCore.shellQuoted("dev-1") == "dev-1")
        #expect(CloudStartCore.shellQuoted("my dev") == "'my dev'")
        #expect(CloudStartCore.shellQuoted("it's") == "'it'\\''s'")
        #expect(CloudStartCore.shellQuoted("a;rm -rf ~") == "'a;rm -rf ~'")
        let message = CloudStartSessionStrings.createFailed("my dev", quoted: CloudStartCore.shellQuoted("my dev"), agent: "claude", reason: "x")
        #expect(message.contains("`cmux cloud start-session --name 'my dev' --agent claude`"))
        #expect(message.hasPrefix("Couldn't create Cloud machine `my dev` (x)"))
    }
}
