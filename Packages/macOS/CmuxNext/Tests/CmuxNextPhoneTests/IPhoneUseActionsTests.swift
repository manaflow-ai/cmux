import AppKit
import CmuxNextActions
import CmuxNextCompat
import CmuxNextDesign
import Testing
@testable import CmuxNextPhone
@testable import CmuxNextPhoneActions

/// iPhone Use's actions: who counts as an agent, who may answer, the approval card, and element lookup.
@MainActor @Suite struct IPhoneUseActionsTests {
    func run(_ origin: ActionOrigin, terminal: String? = nil, chat: String? = nil, home: Bool = false) -> ActionInvocation {
        var invocation = ActionInvocation(origin: origin)
        invocation.callerTerminal = terminal
        invocation.callerAgentSession = chat
        invocation.callerHomeChat = home
        return invocation
    }

    @Test func agentsAreGatedAndPeoplePass() {
        #expect(PhoneAgentGate.agent(run(.user)) == nil)
        #expect(PhoneAgentGate.agent(run(.cli)) == nil, "a shell outside cmux is the person's")
        #expect(PhoneAgentGate.agent(run(.mcp))?.session == "mcp")
        #expect(PhoneAgentGate.agent(run(.mcp, terminal: "t1"))?.session == "terminal:t1")
        #expect(PhoneAgentGate.agent(run(.cli, terminal: "t2"))?.session == "terminal:t2")
        #expect(PhoneAgentGate.agent(run(.user, chat: "s1"))?.session == "chat:s1")
        #expect(PhoneAgentGate.agent(run(.user, home: true))?.session == "home")
    }

    @Test func onlyThePersonAnswers() {
        #expect(PhoneAgentGate.mayAnswer(run(.user)))
        #expect(PhoneAgentGate.mayAnswer(run(.cli)))
        #expect(PhoneAgentGate.mayAnswer(run(.remote)))
        #expect(!PhoneAgentGate.mayAnswer(run(.mcp)))
        #expect(!PhoneAgentGate.mayAnswer(run(.cli, terminal: "t1")), "an agent's terminal could approve itself")
        #expect(!PhoneAgentGate.mayAnswer(run(.user, chat: "s1")))
        #expect(!PhoneAgentGate.mayAnswer(run(.page)))
    }

    @Test func actingActionsAreGatedAndSeeingOnesLook() {
        #expect(PhoneAgentGate.access("phone.doubleTap") == .act)
        #expect(PhoneAgentGate.access("phone.key") == .act)
        #expect(PhoneAgentGate.access("phone.screenshot") == .look)
        #expect(PhoneAgentGate.access("phone.status") == .discover)
        #expect(PhoneAgentGate.access("phone.stopAgents") == nil, "anyone may stop")
    }

    /// New Phone Pane names a phone now (`app_pane_new_phone {device}`): an agent's pane on a real iPhone asks iPhone
    /// Use as `phone.show` does, so the pane is no way around the approval card; a simulator's pane and the person's
    /// own pane open as before. With iPhone Use off, the agent's real-phone pane is refused before anything opens.
    @Test func anAgentsPhonePaneOnARealIPhoneIsAskedLikeShow() async throws {
        let real = PhoneDeviceID(mode: .device, raw: "DEV-1"), simulator = PhoneDeviceID(mode: .simulator, raw: "SIM-1")
        #expect(PhoneAgentGate.paneAccess(real, run(.mcp)) == PhoneAgentGate.access("phone.show"))
        #expect(PhoneAgentGate.paneAccess(real, run(.cli, terminal: "t1")) == .look)
        #expect(PhoneAgentGate.paneAccess(real, run(.user)) == nil, "the person's own pane")
        #expect(PhoneAgentGate.paneAccess(simulator, run(.mcp)) == nil, "a simulator pane opened ungated before")

        let backend = XcodePhoneBackend(runner: FakePhoneRunner())
        let phones = PhoneService(backend: backend, recorder: PhoneRecorder(backend: backend, root: temporaryFolder(), makeID: { "rec" }),
                                  scratch: temporaryFolder())
        phones.iPhoneUse.mode = { .off }
        func device(_ id: PhoneDeviceID) -> PhoneDevice { PhoneDevice(id: id, name: "Foldable", model: "iPhone", osVersion: "iOS 27.0", state: .ready) }
        await #expect(throws: PhoneError.self) { try await PhoneAgentGate.authorizePane(device(real), run(.mcp), phones) }
        try await PhoneAgentGate.authorizePane(device(real), run(.user), phones)
        try await PhoneAgentGate.authorizePane(device(simulator), run(.mcp), phones)
    }

    /// Bluetooth is the only driver an agent's run may still name (owner decision, 2026-12-11): xctest, mirroring
    /// and other words are refused before the phone is touched.
    @Test func aRunMayNameOnlyBluetooth() throws {
        func naming(_ driver: String?) -> ActionInvocation {
            var invocation = run(.mcp)
            if let driver { invocation.arguments["driver"] = .string(driver) }
            return invocation
        }
        #expect(try PhoneAgentGate.driver(naming(nil)) == nil)
        #expect(try PhoneAgentGate.driver(naming("bluetooth")) == .bluetooth)
        for other in ["xctest", "mirroring", "usb"] {
            #expect(throws: PhoneAgentGate.driverRefused) { try PhoneAgentGate.driver(naming(other)) }
        }
    }

    @Test func approvalCardAllowsOnlyByThePerson() {
        let phone = PhoneDeviceID(mode: .device, raw: "DEV-1")
        let agent = IPhoneUseAgent(session: "chat:a", name: "Claude Code")
        let remembering = IPhoneUseApprovalPrompt.spec(IPhoneUseQuestion(id: "q1", phone: phone, phoneName: "Foldable", agent: agent, remember: true))
        #expect(remembering.buttons.map(\.id) == ["once", "session", "always", "never", "deny"])
        let allows = remembering.buttons.filter { $0.id != "deny" && $0.id != "never" }
        #expect(allows.allSatisfy { $0.personOnly })
        #expect(remembering.title.contains("Claude Code") && remembering.title.contains("Foldable"))
        let once = IPhoneUseApprovalPrompt.spec(IPhoneUseQuestion(id: "q2", phone: phone, phoneName: "Foldable", agent: agent, remember: false))
        #expect(once.buttons.map(\.id) == ["once", "session", "deny"])
        #expect(IPhoneUseApprovalPrompt.answer(CmuxDialogAnswer(button: "once", role: .default)) == .once)
        #expect(IPhoneUseApprovalPrompt.answer(CmuxDialogAnswer(button: "always", role: .normal, isDismissal: true)) == .deny,
                "a card that closed unanswered denies")
    }

    /// The approval card shows over cmux's window in front, never only app-wide: the app-wide panel hides while
    /// another app is active, so the card sat in the accessibility tree undrawn (iphone-use-preview3, 2026-12-12)
    /// unless cmux took the person's focus. A real question from the session reaches the dialog center.
    @Test func approvalCardShowsOverTheWindowInFront() async throws {
        let phone = PhoneDeviceID(mode: .device, raw: "DEV-1")
        let agent = IPhoneUseAgent(session: "chat:a", name: "Claude Code")
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        func ask(over front: NSWindow?) async throws -> CmuxDialogCenter.Record {
            let center = CmuxDialogCenter(host: CmuxDialogHeadlessHost())
            let use = IPhoneUseSession(file: nil)
            use.mode = { .askEveryTime }
            let prompt = IPhoneUseApprovalPrompt(window: { front }, center: center)
            prompt.follow(use)
            let asking = Task { try await use.authorize(phone, phoneName: "Foldable", agent: agent, access: .act) }
            for _ in 0..<200 where center.records.isEmpty { await Task.yield() }
            let record = try #require(center.records.first, "the question reached the dialog center")
            #expect(center.press(record.id, button: "deny"))
            await #expect(throws: PhoneError.self) { try await asking.value }
            return record
        }
        let shown = try await ask(over: window)
        #expect(shown.scope == "window", "over the window in front, drawn while another app is active")
        #expect(shown.spec.identifier == "iphoneUse.approval")
        #expect(try await ask(over: nil).scope == "app", "app-wide only with no window open")
        if case .window(let over) = IPhoneUseApprovalPrompt.scope(over: window) { #expect(over === window) } else { Issue.record("not over the window") }
    }

    @Test func elementsResolveByIndexIdentifierOrLabel() {
        let frame = PhoneRect(x: 10, y: 20, width: 100, height: 40)
        let button = PhoneElement(role: "button", label: "Done", identifier: "done-button", frame: frame)
        let field = PhoneElement(role: "textField", label: "Name", value: "Aziz", frame: PhoneRect(x: 0, y: 0, width: 10, height: 10))
        let tree = PhoneElement(role: "application", frame: PhoneRect(x: 0, y: 0, width: 400, height: 800), children: [button, field])
        #expect(PhoneElementLookup.find("1", in: tree) == button)
        #expect(PhoneElementLookup.find("e2", in: tree) == field)
        #expect(PhoneElementLookup.find("done-button", in: tree) == button)
        #expect(PhoneElementLookup.find("done", in: tree) == button)
        #expect(PhoneElementLookup.find("aziz", in: tree) == field)
        #expect(PhoneElementLookup.find("Nope", in: tree) == nil)
        #expect(PhoneElementLookup.find("1", in: tree)?.frame.center == PhonePoint(x: 60, y: 40))
    }

    @Test func settingsListsSavedApprovals() {
        let backend = XcodePhoneBackend(runner: FakePhoneRunner())
        let phones = PhoneService(backend: backend, recorder: PhoneRecorder(backend: backend, root: temporaryFolder(), makeID: { "rec" }),
                                  scratch: temporaryFolder())
        #expect(IPhoneUsePage.rows(phones).isEmpty)
        phones.iPhoneUse.setSaved("dev:A", allowed: true)
        phones.iPhoneUse.setSaved("dev:B", allowed: false)
        let rows = IPhoneUsePage.rows(phones)
        #expect(rows.map(\.phoneID) == ["dev:A", "dev:B"])
        #expect(rows.map(\.decision) == ["always", "never"])
        #expect(rows.first?.name == "dev:A", "a phone this Mac does not see shows its id")
        phones.iPhoneUse.forget("dev:A")
        #expect(IPhoneUsePage.rows(phones).map(\.phoneID) == ["dev:B"])
    }

    /// The first `phone status` after launch said "screenshot, record" beside a ready Bluetooth driver, so an agent read
    /// the phone as one it could not touch (iphone-use-preview15, 2026-12-18): its inputs are read after the driver's.
    @Test func statusInputsFollowTheReadinessItJustRead() async throws {
        let runner = FakePhoneRunner()
        runner.answer(["simctl", "list"], PhoneCommandResult(status: 0, stdout: try fixture("simctl-list")))
        runner.answer(["devicectl", "list"], PhoneCommandResult(status: 0, stdout: try fixture("devicectl-list")))
        let drivers = IPhoneDriverRegistry()
        drivers.register(ConnectsOnSecondReadDriver())
        let backend = XcodePhoneBackend(runner: runner, drivers: drivers)
        let phones = PhoneService(backend: backend, recordings: temporaryFolder().appending(path: "recordings"), scratch: temporaryFolder(),
                                  drivers: drivers)
        _ = try await phones.reload()
        let phone = try #require(phones.devices.first { $0.mode == .device })
        #expect(!drivers.hasReadyDriver(phone.id.raw), "the list's read found the link down")
        var invocation = ActionInvocation(origin: .user)
        invocation.arguments["device"] = .string(phone.id.description)
        let status = try await IPhoneUseActions.status(invocation, phones)
        guard case .array(let inputs)? = status["inputs"] else { Issue.record("no inputs: \(status)"); return }
        #expect(inputs.contains(.string("touch")), "\(inputs)")
        #expect(inputs.contains(.string("keyboard")), "\(inputs)")
        #expect(status["driver"] == .string("bluetooth"))
    }

    @Test func phoneUINumbersElementsAsTheLookupReadsThem() throws {
        let button = PhoneElement(role: "Button", label: "Done", frame: PhoneRect(x: 0, y: 0, width: 10, height: 10))
        let tree = PhoneElement(role: "Application", frame: PhoneRect(x: 0, y: 0, width: 100, height: 100), children: [button])
        let json = try PhoneLookAnswers.treeJSON(tree)
        #expect(json.contains("\"id\":\"e0\"") && json.contains("\"id\":\"e1\""))
        #expect(PhoneElementLookup.find("e1", in: tree) == button)
    }

    @Test func refusalsKeepTheirCode() {
        let failure = PhoneActionBinding.failure(PhoneError.iPhoneUseDenied(code: "phone_never_allowed", message: "Never"))
        #expect(failure.code == "phone_never_allowed")
        #expect(PhoneActionBinding.failure(PhoneError.outsideScreen).code == nil)
    }

    /// No run may pick xctest or mirroring: Bluetooth is iPhone Use's only public way (the owner, 2026-12-11).
    @Test func onlyBluetoothMayBeNamedAsTheDriver() throws {
        #expect(try PhoneAgentGate.driver(ActionInvocation(arguments: ["driver": .string("bluetooth")])) == .bluetooth)
        #expect(try PhoneAgentGate.driver(ActionInvocation(arguments: [:])) == nil)
        for name in ["xctest", "mirroring", "usb"] {
            #expect(throws: PhoneError.self) { try PhoneAgentGate.driver(ActionInvocation(arguments: ["driver": .string(name)])) }
        }
    }
}

/// A Bluetooth driver whose link is down at the first readiness read (the phone list's) and up from the second (the
/// status's own read connects it).
private final class ConnectsOnSecondReadDriver: IPhoneDeviceDriver {
    let kind = IPhoneDriverKind.bluetooth
    private let reads = Mutex<[String: Int]>([:])
    func readiness(_ udid: String) async -> IPhoneDriverReadiness {
        let count = reads.withLock { $0[udid, default: 0] += 1; return $0[udid]! }
        return count > 1 ? .ready : .needsSetup("Pair it.")
    }
    func screenshot(_ udid: String, to file: URL) async throws {}
    func screenPoints(_ udid: String) async throws -> PhonePoint { PhonePoint(x: 430, y: 932) }
    func send(_ input: PhoneInput, to udid: String) async throws {}
}
