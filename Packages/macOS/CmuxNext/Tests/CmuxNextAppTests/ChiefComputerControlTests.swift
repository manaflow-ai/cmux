import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextHomeEngine
import CmuxNextHostedChief
import Foundation
import Testing

/// Chief computer take-over: who drives a Chief's computer. A Cloud machine's lease lives in the
/// app (`cloud computer-control`, ``ChiefComputerControlStore``); a Cloud Chief's own sandbox's lives
/// in the Worker, reached through its owner routes (``ChiefComputerControlClient``). The profile's
/// Computer tab reads both through ``AppServices/chiefComputerControlSource(agent:machine:)``.
@MainActor @Suite(.serialized)
struct ChiefComputerControlTests {
    // MARK: `cloud computer-control` through the registry

    static func services() -> AppServices {
        let services = CloudListMachinesTests.services()
        services.cloud.computerControl.now = { 1_700_000_000_000 }
        return services
    }

    static func machine() -> String { "vm-control-\(UUID().uuidString.prefix(8).lowercased())" }

    /// The run's result, or the refusal.
    static func run(_ services: AppServices, _ arguments: [String: ActionValue], origin: ActionOrigin) async -> (fields: [String: ActionResultValue]?, refusal: String?) {
        var captured: (work: [ActionWork], results: [ActionResultWork]) = ([], [])
        let refusal = services.registry.capturingRefusal {
            captured = services.registry.capturingRun {
                _ = services.registry.perform("cloud.computerControl", invocation: ActionInvocation(arguments: arguments, origin: origin))
            }
        }
        guard let task = captured.results.first, case .success(let fields) = await task.value else { return (nil, refusal) }
        return (fields, refusal)
    }

    @Test func aMachineNobodyChangedIsTheChiefs() async throws {
        let services = Self.services()
        let machine = Self.machine()
        let answer = await Self.run(services, ["machine": .string(machine), "action": .string("status")], origin: .mcp)
        let fields = try #require(answer.fields, "refused: \(answer.refusal ?? "")")
        #expect(fields["machine"] == .string(machine))
        #expect(fields["holder"] == .string("chief"))
        #expect(fields["since_ms"] == .int(0))
        #expect(fields["reason"] == nil)
    }

    /// The Chief asks the person (its tool runs as the CLI), the profile and its next `status` see
    /// the person holding it with the reason, and the Chief's own hand_back ends its ask.
    @Test func theChiefAsksThePersonAndEndsItsOwnAsk() async throws {
        let services = Self.services()
        let machine = Self.machine()
        _ = MachineIconTests.cloudMachine(services, id: machine)
        let source = try #require(services.chiefComputerControlSource(agent: nil, machine: machine))
        var changes = 0
        let token = source.observe { changes += 1 }

        let asked = await Self.run(services, ["machine": .string(machine), "action": .string("request_human"),
                                              "reason": .string("  Sign in to Gmail  ")], origin: .cli)
        let fields = try #require(asked.fields, "refused: \(asked.refusal ?? "")")
        #expect(fields["holder"] == .string("human"))
        #expect(fields["since_ms"] == .int(1_700_000_000_000))
        #expect(fields["reason"] == .string("Sign in to Gmail"))
        #expect(source.state() == HomeChiefComputerControlState(holder: .human, sinceMs: 1_700_000_000_000, reason: "Sign in to Gmail"))
        #expect(changes == 1)

        let status = await Self.run(services, ["machine": .string(machine), "action": .string("status")], origin: .mcp)
        #expect(status.fields?["holder"] == .string("human"))

        let released = await Self.run(services, ["machine": .string(machine), "action": .string("hand_back")], origin: .cli)
        #expect(released.fields?["holder"] == .string("chief"), "refused: \(released.refusal ?? "")")
        #expect(source.state()?.holder == .chief)
        #expect(changes == 2)
        withExtendedLifetime(token) {}
    }

    /// A person who took over keeps it: automation cannot hand it back to the Chief; the person can.
    @Test func onlyThePersonGivesBackWhatThePersonTookOver() async throws {
        let services = Self.services()
        let machine = Self.machine()
        let source = try #require(services.chiefComputerControlSource(agent: nil, machine: machine))
        try await source.takeOver()
        #expect(source.state()?.holder == .human)

        let refused = await Self.run(services, ["machine": .string(machine), "action": .string("hand_back")], origin: .cli)
        #expect(refused.fields == nil)
        #expect(refused.refusal?.hasPrefix("computer.user_origin_required") == true)
        #expect(source.state()?.holder == .human)

        // A later ask from the Chief changes nothing while the person drives.
        _ = await Self.run(services, ["machine": .string(machine), "action": .string("request_human"), "reason": .string("x")], origin: .cli)
        #expect(source.state()?.reason == nil)

        try await source.handBack()
        #expect(source.state()?.holder == .chief)
    }

    /// T45 (Aziz, 2026-12-06: "everything should be allowed by default"): another client (the person's phone,
    /// another Mac) changes the lease as automation on this Mac does; it was refused ("changes only on this Mac").
    /// The person's own gesture still owns a take-over, for it as for the CLI.
    @Test func anotherClientChangesTheLeaseAsThisMacsAutomationDoes() async throws {
        let services = Self.services()
        let machine = Self.machine()
        _ = MachineIconTests.cloudMachine(services, id: machine)
        let asked = await Self.run(services, ["machine": .string(machine), "action": .string("request_human"),
                                              "reason": .string("Sign in")], origin: .remote)
        #expect(asked.fields?["holder"] == .string("human"), "refused: \(asked.refusal ?? "")")
        let status = await Self.run(services, ["machine": .string(machine), "action": .string("status")], origin: .remote)
        #expect(status.fields?["holder"] == .string("human"))
        let released = await Self.run(services, ["machine": .string(machine), "action": .string("hand_back")], origin: .remote)
        #expect(released.fields?["holder"] == .string("chief"), "refused: \(released.refusal ?? "")")
        for origin in [ActionOrigin.remote, .cli] {
            let takeOver = await Self.run(services, ["machine": .string(machine), "action": .string("take_over")], origin: origin)
            #expect(takeOver.refusal?.hasPrefix("computer.user_origin_required") == true, "\(origin)")
        }
        #expect(services.cloud.computerControl.state(.machine(machine))?.holder == .chief)
    }

    @Test func aRunWithoutAMachineOrWithAnUnknownActionIsRefused() async {
        let services = Self.services()
        let noMachine = await Self.run(services, ["action": .string("status")], origin: .cli)
        #expect(noMachine.fields == nil && noMachine.refusal != nil)
        let badID = await Self.run(services, ["machine": .string("../etc"), "action": .string("status")], origin: .cli)
        #expect(badID.fields == nil && badID.refusal != nil)
        let badAction = await Self.run(services, ["machine": .string(Self.machine()), "action": .string("grab")], origin: .cli)
        #expect(badAction.fields == nil && badAction.refusal != nil)
        // An ask about a machine this app does not list posts no banner.
        let unknown = Self.machine()
        let ask = await Self.run(services, ["machine": .string(unknown), "action": .string("request_human")], origin: .cli)
        #expect(ask.fields == nil && ask.refusal != nil)
        #expect(services.cloud.computerControl.state(.machine(unknown)) == .chief)
    }

    /// A run nested in a CLI or agent run (its scope's origin) is automation even though the nested
    /// invocation says `user`: it cannot give back what the person took over.
    @Test func aNestedRunInsideAutomationIsNotThePerson() async throws {
        let services = Self.services()
        let machine = Self.machine()
        let source = try #require(services.chiefComputerControlSource(agent: nil, machine: machine))
        try await source.takeOver()
        let refusal = ActionRunScope.$current.withValue(ActionRunScope(origin: .cli, allowsViewChange: false)) {
            services.registry.capturingRefusal {
                _ = services.registry.perform("cloud.computerControl", invocation: ActionInvocation(
                    arguments: ["machine": .string(machine), "action": .string("hand_back")], origin: .user))
            }
        }
        #expect(refusal != nil)
        #expect(source.state()?.holder == .human)
    }

    /// Only the person takes over: the Chief's take_over (CLI, MCP) is refused with
    /// `computer.user_origin_required` and changes nothing.
    @Test func automationCannotTakeOver() async {
        let services = Self.services()
        let machine = Self.machine()
        for origin in [ActionOrigin.cli, .mcp, .script] {
            let answer = await Self.run(services, ["machine": .string(machine), "action": .string("take_over")], origin: origin)
            #expect(answer.fields == nil)
            #expect(answer.refusal?.hasPrefix("computer.user_origin_required") == true, "\(origin): \(answer.refusal ?? "")")
        }
        #expect(services.cloud.computerControl.state(.machine(machine)) == .chief)
    }

    /// While the person holds a machine's computer, automation (the Chief's tool runs as the CLI, an
    /// agent as MCP) may not exec there, write its files or start a chat on it: refused with
    /// `computer.human_has_control`, as the Worker refuses a Cloud Chief's exec on its own sandbox.
    @Test func automationCannotExecWriteOrChatOnAComputerThePersonHolds() async throws {
        let services = Self.services()
        let machine = Self.machine()
        _ = MachineIconTests.cloudMachine(services, id: machine)
        let source = try #require(services.chiefComputerControlSource(agent: nil, machine: machine))
        try await source.takeOver()
        let runs: [(ActionID, [String: ActionValue])] = [
            ("cloudExec", ["command": .string("echo hi")]),
            ("cloudFileWrite", ["path": .string("/tmp/x"), "contents": .string("x")]),
            ("cloudFileMkdir", ["path": .string("/tmp/d")]),
            ("cloudFileRemove", ["path": .string("/tmp/x")]),
            ("cloudStartSession", ["agent": .string("claude")]),
        ]
        for (id, arguments) in runs {
            let invoke = try #require(services.registry.action(for: id)?.invoke, "\(id) is not bound")
            for origin in [ActionOrigin.cli, .mcp] {
                var work: [ActionWork] = []
                let refusal = services.registry.capturingRefusal {
                    work = services.registry.capturingRun {
                        invoke(ActionInvocation(target: ActionTargetRef(kind: .machine, id: machine), arguments: arguments, origin: origin))
                    }.work
                }
                #expect(refusal?.hasPrefix("computer.human_has_control") == true, "\(id) from \(origin): \(refusal ?? "not refused")")
                #expect(work.isEmpty, "\(id) from \(origin) started work")
            }
        }
        // The person's own gesture passes the lease; once given back, automation passes it too.
        let store = services.cloud.computerControl
        #expect(throws: Never.self) { try store.checkNotHeld(machine: machine, byPerson: true) }
        #expect(throws: ChiefComputerControlStore.Refusal.humanHasControl) { try store.checkNotHeld(machine: machine, byPerson: false) }
        try await source.handBack()
        #expect(throws: Never.self) { try store.checkNotHeld(machine: machine, byPerson: false) }
        // A machine nobody took over is the Chief's.
        #expect(throws: Never.self) { try store.checkNotHeld(machine: Self.machine(), byPerson: false) }
    }

    /// A machine's hold ends by itself ten minutes after the person's last input, computed when read
    /// (the viewer reports input under the id in lower case). Until then automation stays refused; after
    /// it, a late input does not bring the hold back.
    @Test func aHoldOnAMachineEndsTenMinutesAfterThePersonsLastInput() throws {
        let store = ChiefComputerControlStore()
        var clock: Int64 = 1_000_000
        store.now = { clock }
        let idle = ChiefComputerControlStore.leaseIdleMs
        #expect(idle == 600_000, "the Worker's LEASE_IDLE_MS")
        let machine = "VM-Lease"
        let viewer = HomeChiefComputerControlSource.machine(machine.lowercased(), store: store, openInteractive: {})
        var changes = 0
        let token = store.observe(.machine(machine)) { changes += 1 }
        try store.perform(.takeOver, machine: machine, byPerson: true)
        #expect(changes == 1)

        clock += idle - 1
        #expect(store.state(.machine(machine))?.holder == .human)
        viewer.noteInput?()
        let lastInput = clock
        clock += idle - 1
        #expect(store.state(.machine(machine))?.holder == .human, "the input restarted the clock")
        #expect(throws: ChiefComputerControlStore.Refusal.humanHasControl) { try store.checkNotHeld(machine: machine, byPerson: false) }

        clock += 1
        #expect(throws: Never.self) { try store.checkNotHeld(machine: machine, byPerson: false) }
        #expect(store.state(.machine(machine)) == HomeChiefComputerControlState(holder: .chief, sinceMs: lastInput + idle))
        #expect(changes == 2, "observers hear it once")

        viewer.noteInput?()
        #expect(store.state(.machine(machine))?.holder == .chief, "a late input does not bring it back")
        // The person takes it again: a new hold, with its own ten minutes.
        try store.perform(.takeOver, machine: machine, byPerson: true)
        #expect(store.state(.machine(machine))?.sinceMs == clock)
        withExtendedLifetime(token) {}
    }

    /// A Chief's ask nobody answered ends too, with its notice; a person's take-over of it restarts the clock.
    @Test func aChiefsAskOnAMachineExpiresAndWithdrawsItsNotice() throws {
        let store = ChiefComputerControlStore()
        var clock: Int64 = 1_000_000
        store.now = { clock }
        let idle = ChiefComputerControlStore.leaseIdleMs
        var ended: [String] = []
        store.onAskEnded = { ended.append($0) }
        try store.perform(.requestHuman, machine: "vm-ask", reason: "Sign in", byPerson: false)
        #expect(store.state(.machine("vm-ask"))?.reason == "Sign in")
        clock += idle
        #expect(store.state(.machine("vm-ask")) == HomeChiefComputerControlState(holder: .chief, sinceMs: 1_000_000 + idle))
        #expect(ended == ["vm-ask"])
        #expect(store.state(.machine("vm-ask"))?.holder == .chief)
        #expect(ended == ["vm-ask"], "only the read that ended it withdraws the notice")

        try store.perform(.requestHuman, machine: "vm-ask", reason: "Sign in", byPerson: false)
        clock += idle - 1
        try store.perform(.takeOver, machine: "vm-ask", byPerson: true)
        clock += idle - 1
        #expect(store.state(.machine("vm-ask"))?.holder == .human, "the take-over counts as input")
    }

    /// A sandbox's lease is the Worker's: this store never ends it by its own clock.
    @Test func aSandboxLeaseDoesNotExpireHere() {
        let store = ChiefComputerControlStore()
        var clock: Int64 = 1_000_000
        store.now = { clock }
        store.apply(agent: Self.agent, state: HomeChiefComputerControlState(holder: .human, sinceMs: 1_000_000), entitled: nil)
        clock += 10 * ChiefComputerControlStore.leaseIdleMs
        #expect(store.state(.agent(Self.agent))?.holder == .human)
    }

    /// The Worker's since_ms only grows: a status read that left before a take-over's reply never
    /// writes the older lease back.
    @Test func anOlderSandboxAnswerNeverOverwritesANewerOne() {
        let store = ChiefComputerControlStore()
        store.apply(agent: Self.agent, state: HomeChiefComputerControlState(holder: .human, sinceMs: 9), entitled: nil)
        store.apply(agent: Self.agent, state: HomeChiefComputerControlState(holder: .chief, sinceMs: 5), entitled: true)
        #expect(store.state(.agent(Self.agent)) == HomeChiefComputerControlState(holder: .human, sinceMs: 9))
        #expect(store.entitled(agent: Self.agent) == true)
        store.apply(agent: Self.agent, state: HomeChiefComputerControlState(holder: .chief, sinceMs: 12), entitled: nil)
        #expect(store.state(.agent(Self.agent))?.holder == .chief)
        store.apply(agent: Self.agent, state: HomeChiefComputerControlState(holder: .human, sinceMs: 20), entitled: nil)
        store.apply(agent: Self.agent, state: .chief, entitled: nil)
        #expect(store.state(.agent(Self.agent)) == .chief, "a reset lease (since_ms 0) lands")
    }

    /// A Cloud machine's source opens its desktop and also types the popup screen's input on the machine
    /// (`HomeChiefComputerRoute.machineInputCommand` through the machine API, #51244; keys and paste, #68980).
    @Test func aMachineSourceOpensTheDesktopAndSendsInputOnTheMachine() throws {
        let services = Self.services()
        let source = try #require(services.chiefComputerControlSource(agent: nil, machine: Self.machine()))
        #expect(source.send != nil)
        #expect(source.openInteractive != nil)
        #expect(services.chiefComputerControlSource(agent: nil, machine: nil) == nil)
        #expect(services.chiefComputerControlSource(agent: "not an agent", machine: nil) == nil)
    }

    // MARK: The sandbox routes against a stub transport

    @MainActor
    final class Transport {
        var calls: [(method: String, path: String, body: [String: Any]?)] = []
        var replies: [(Int, String)] = []

        var send: HomeChiefHostedEngine.Send {
            { [self] method, path, body in
                calls.append((method, path, body.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }))
                let reply = replies.isEmpty ? (500, "{}") : replies.removeFirst()
                return (reply.0, Data(reply.1.utf8))
            }
        }
    }

    static let agent = "agent_01JABCDEFGHJKMNPQRSTVWXYZ0"

    @Test func inputMapsToTheRouteJSON() {
        func body(_ input: HomeChiefComputerInput) -> NSDictionary { ChiefComputerControlClient.inputBody(input) as NSDictionary }
        #expect(body(.click(x: 10, y: 20, button: 3, count: 2)) == ["op": "click", "x": 10, "y": 20, "button": "right", "count": 2] as NSDictionary)
        #expect(body(.click(x: 1, y: 1, button: 1, count: 1))["button"] as? String == "left")
        #expect(body(.move(x: 1, y: 2)) == ["op": "move", "x": 1, "y": 2] as NSDictionary)
        #expect(body(.drag(fromX: 1, fromY: 2, toX: 3, toY: 4)) == ["op": "drag", "x": 1, "y": 2, "to_x": 3, "to_y": 4] as NSDictionary)
        #expect(body(.scroll(x: 5, y: 6, direction: "down", amount: 3)) == ["op": "scroll", "x": 5, "y": 6, "direction": "down", "amount": 3] as NSDictionary)
        #expect(body(.type("hello")) == ["op": "type", "text": "hello"] as NSDictionary)
        #expect(body(.key("ctrl+l")) == ["op": "key", "keys": "ctrl+l"] as NSDictionary)
    }

    /// The sandbox source reads the lease when the tab observes, takes over through the control
    /// route, sends input through the input route, and on `computer.not_human` reads the lease again.
    @Test func theSandboxSourceDrivesTheOwnerRoutes() async throws {
        let transport = Transport()
        let store = ChiefComputerControlStore()
        let client = ChiefComputerControlClient(send: transport.send)
        let source = HomeChiefComputerControlSource.sandbox(agent: Self.agent, store: store, client: client)
        #expect(source.state() == nil)
        #expect(source.openInteractive == nil)

        var changes = 0
        transport.replies = [(200, #"{"ok":true,"value":{"used":true,"computer":null,"control":{"holder":"chief","since_ms":5},"entitled":true}}"#)]
        let token = source.observe { changes += 1 }
        await Self.drain(store, agent: Self.agent)
        #expect(transport.calls.first?.method == "GET")
        #expect(transport.calls.first?.path == "v1/chiefs/\(Self.agent)/computer")
        #expect(source.state() == HomeChiefComputerControlState(holder: .chief, sinceMs: 5))
        #expect(store.entitled(agent: Self.agent) == true)
        #expect(changes == 1)

        transport.replies = [(200, #"{"ok":true,"value":{"control":{"holder":"human","since_ms":9}}}"#)]
        try await source.takeOver()
        #expect(transport.calls.last?.method == "POST")
        #expect(transport.calls.last?.path == "v1/chiefs/\(Self.agent)/computer/control")
        #expect(transport.calls.last?.body?["action"] as? String == "take_over")
        #expect(source.state()?.holder == .human)
        #expect(changes == 2)

        let send = try #require(source.send)
        transport.replies = [(200, #"{"ok":true,"value":{"done":true,"control":{"holder":"human","since_ms":10}}}"#)]
        try await send(.type("hi"))
        #expect(transport.calls.last?.path == "v1/chiefs/\(Self.agent)/computer/input")
        #expect(transport.calls.last?.body?["op"] as? String == "type")
        #expect(transport.calls.last?.body?["text"] as? String == "hi")
        #expect(source.state() == HomeChiefComputerControlState(holder: .human, sinceMs: 10))

        transport.replies = [(409, #"{"ok":false,"error":{"code":"computer.not_human","message":"The Chief has the computer."}}"#),
                             (200, #"{"ok":true,"value":{"used":true,"control":{"holder":"chief","since_ms":11}}}"#)]
        await #expect(throws: ChiefComputerControlClient.Failure.self) { try await send(.key("Return")) }
        await Self.drain(store, agent: Self.agent)
        #expect(source.state() == HomeChiefComputerControlState(holder: .chief, sinceMs: 11))
        withExtendedLifetime(token) {}
    }

    /// The profile's own status read every few seconds carries the lease into the store.
    @Test func theTabsStatusReadFeedsTheLease() async throws {
        let transport = Transport()
        let store = ChiefComputerControlStore()
        transport.replies = [(200, #"{"ok":true,"value":{"used":true,"control":{"holder":"human","since_ms":3,"reason":"Pick a seat"},"entitled":false}}"#)]
        let send = ChiefComputerControlClient.feeding(transport.send, into: store)
        _ = try await send("GET", "v1/chiefs/\(Self.agent)/computer", nil)
        #expect(store.state(.agent(Self.agent)) == HomeChiefComputerControlState(holder: .human, sinceMs: 3, reason: "Pick a seat"))
        #expect(store.entitled(agent: Self.agent) == false)
    }

    // MARK: Set Up Computer's refusals, and a Chief of this Mac's own computer

    /// A server that makes no Chief computers (the route missing: 404; or 409 computer.unavailable)
    /// is not a failure to retry; a full owner (computer.local_limit) is its own refusal; any other
    /// refusal stays the route's ``ChiefComputerControlClient/Failure`` (Try again).
    @Test func setUpTellsANoComputerServerAndAFullOwnerFromAFailure() async {
        let transport = Transport()
        let client = ChiefComputerControlClient(send: transport.send)
        transport.replies = [(404, #"{"ok":false,"error":{"code":"not_found","message":"no route"}}"#)]
        await #expect(throws: HomeChiefProfileView.SetUpRefusal.unavailable) { try await client.provision(agent: Self.agent) }
        transport.replies = [(409, #"{"ok":false,"error":{"code":"computer.unavailable","message":"off"}}"#)]
        await #expect(throws: HomeChiefProfileView.SetUpRefusal.unavailable) { try await client.provision(agent: "local:conv_mario") }
        transport.replies = [(409, #"{"ok":false,"error":{"code":"computer.local_limit","message":"full","cap":3}}"#)]
        await #expect(throws: HomeChiefProfileView.SetUpRefusal.localLimit) { try await client.provision(agent: "local:conv_mario") }
        transport.replies = [(502, #"{"ok":false,"error":{"code":"computer.unreachable","message":"slow"}}"#)]
        await #expect(throws: ChiefComputerControlClient.Failure.self) { try await client.provision(agent: "local:conv_mario") }
        transport.replies = [(403, #"{"ok":false,"error":{"code":"cloud.plan.required","message":"plan"}}"#)]
        await #expect(throws: ChiefComputerControlClient.Failure.self) { try await client.provision(agent: "local:conv_mario") }
        #expect(transport.calls.map(\.path) == ["v1/chiefs/\(Self.agent)/computer/control"] + Array(repeating: "v1/local-chiefs/conv_mario/computer/control", count: 4))
        #expect(transport.calls.allSatisfy { $0.method == "POST" && $0.body?["action"] as? String == "provision" })
    }

    /// A Chief of this Mac's computer is keyed `local:<conversation>` and reaches the owner's
    /// `v1/local-chiefs/<id>/computer…` routes; nothing else becomes a route.
    @Test func aLocalChiefsComputerUsesItsOwnRoutes() async throws {
        #expect(HomeChiefComputerRoute.localKey("conv_mario") == "local:conv_mario")
        #expect(HomeChiefComputerRoute.localKey("a b") == nil)
        #expect(HomeChiefComputerRoute.localKey(String(repeating: "a", count: 65)) == nil)
        #expect(HomeChiefComputerRoute.base(of: "local:conv_mario") == "v1/local-chiefs/conv_mario")
        #expect(HomeChiefComputerRoute.base(of: Self.agent) == "v1/chiefs/\(Self.agent)")
        #expect(HomeChiefComputerRoute.base(of: "local:../x") == nil)
        #expect(HomeChiefComputerRoute.base(of: "vm-1") == nil)
        let transport = Transport()
        let store = ChiefComputerControlStore()
        transport.replies = [(200, #"{"ok":true,"value":{"used":true,"control":{"holder":"chief","since_ms":4},"entitled":true}}"#)]
        let send = ChiefComputerControlClient.feeding(transport.send, into: store)
        _ = try await send("GET", "v1/local-chiefs/conv_mario/computer", nil)
        #expect(store.state(.agent("local:conv_mario")) == HomeChiefComputerControlState(holder: .chief, sinceMs: 4))
        let source = HomeChiefComputerControlSource.sandbox(agent: "local:conv_mario", store: store, client: ChiefComputerControlClient(send: transport.send))
        transport.replies = [(200, #"{"ok":true,"value":{"control":{"holder":"human","since_ms":9}}}"#)]
        try await source.takeOver()
        #expect(transport.calls.last?.path == "v1/local-chiefs/conv_mario/computer/control")
        #expect(transport.calls.last?.body?["action"] as? String == "take_over")
    }

    /// `cmux cloud chief-computer` (the local Chief's `cloud_computer` on its own computer): the op and
    /// its arguments go to the act route as one body, the route's value comes back as the result,
    /// and its refusal keeps its code; a bad request is refused before any send. Another client (the
    /// person's phone) reaches the route as this Mac does (T45; it was refused here before).
    @Test func theChiefsOwnVerbsGoToTheActRouteAndKeepTheLeaseRefusal() async throws {
        let services = Self.services()
        let transport = Transport()
        let client = ChiefComputerControlClient(send: transport.send)
        #expect(services.registry.bindEffect("cloud.chiefComputer") { client.actEffect($0) })
        func run(_ arguments: [String: ActionValue], origin: ActionOrigin = .mcp) async -> (Result<[String: ActionResultValue], ActionWorkFailure>?, String?) {
            var captured: (work: [ActionWork], results: [ActionResultWork]) = ([], [])
            let refusal = services.registry.capturingRefusal {
                captured = services.registry.capturingRun {
                    _ = services.registry.perform("cloud.chiefComputer", invocation: ActionInvocation(arguments: arguments, origin: origin))
                }
            }
            return (await captured.results.first?.value, refusal)
        }
        transport.replies = [(200, #"{"ok":true,"value":{"done":"click","image":"/9j/","screen":{"width":1280,"height":800}}}"#)]
        let (clicked, _) = await run(["chief": .string("chief:conv_mario"), "op": .string("click"), "args": .string(#"{"x":3,"y":4,"shot":false,"op":"setup"}"#)])
        guard case .success(let fields)? = clicked else { Issue.record("no result: \(String(describing: clicked))"); return }
        #expect(fields["done"] == .string("click"))
        #expect(fields["image"] == .string("/9j/"))
        #expect(fields["screen"] == .object(["width": .int(1280), "height": .int(800)]))
        #expect(transport.calls.last?.method == "POST")
        #expect(transport.calls.last?.path == "v1/local-chiefs/conv_mario/computer/act")
        #expect(transport.calls.last?.body as NSDictionary? == ["op": "click", "x": 3, "y": 4, "shot": false] as NSDictionary)

        transport.replies = [(409, #"{"ok":false,"error":{"code":"computer.human_has_control","message":"The person has the computer."}}"#)]
        let (held, _) = await run(["chief": .string("conv_mario"), "op": .string("type"), "args": .string(#"{"text":"x"}"#)])
        guard case .failure(let failure)? = held else { Issue.record("not refused: \(String(describing: held))"); return }
        #expect(failure.code == "computer.human_has_control")

        transport.replies = [(200, #"{"ok":true,"value":{"done":"click"}}"#)]
        let (fromPhone, remote) = await run(["chief": .string("chief:conv_mario"), "op": .string("click")], origin: .remote)
        #expect(remote == nil)
        guard case .success(let phoneFields)? = fromPhone else { Issue.record("no result: \(String(describing: fromPhone))"); return }
        #expect(phoneFields["done"] == .string("click"))
        #expect(transport.calls.last?.path == "v1/local-chiefs/conv_mario/computer/act")

        let sent = transport.calls.count
        let (_, badOp) = await run(["chief": .string("chief:conv_mario"), "op": .string("setup")])
        #expect(badOp != nil)
        let (_, badChief) = await run(["chief": .string("machine:vm-1"), "op": .string("click")])
        #expect(badChief != nil)
        #expect(transport.calls.count == sent)
    }

    /// Waits for the store's status read in flight for `agent` to land.
    static func drain(_ store: ChiefComputerControlStore, agent: String) async {
        await store.refreshTask(agent: agent)?.value
    }
}
