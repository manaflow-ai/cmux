import AppKit
import CmuxNextActions
import CmuxNextPhone
import Foundation
import Testing
@testable import CmuxNextApp
@testable import CmuxNextDaemon

/// New Phone Pane (was New Simulator Pane) ran `phone.show`, which selects the window's one phone tab: with a phone
/// tab open, nothing new appeared (2026-12-11 feedback: "New simulator pane doesn't open another simulator pane"). It
/// opens a phone tab in a new split right of the targeted pane, every time. An agent driving a real iPhone names it
/// (`app_pane_new_phone {device}`, 2026-12-18): the pane shows that phone, a tab already showing it in the window is
/// not opened twice, and a real iPhone's pane asks iPhone Use as `phone.show` does.
@MainActor @Suite(.serialized, .timeLimit(.minutes(2)))
struct NewPhonePaneTests {
    static let simulator = PhoneDevice(id: PhoneDeviceID(mode: .simulator, raw: "SIM-1"), name: "iPhone 18", model: "iPhone 18",
                                       osVersion: "iOS 27.0", state: .ready)
    static let iPhone = PhoneDevice(id: PhoneDeviceID(mode: .device, raw: "DEV-1"), name: "Foldable", model: "iPhone 18 Pro",
                                    osVersion: "iOS 27.0", state: .ready, transport: "usb")

    /// A connected local pane whose daemon makes page tabs in a new split, a phone page over `phones`, and the tabs
    /// made (page, route, split).
    @MainActor final class Harness {
        let fixture: CloudFileRoutingTests.Fixture
        let page: PhonePageTab
        let folder: URL
        var made: [(page: String, route: String?, split: ConversationTabSplit?)] = []

        init(_ devices: [PhoneDevice]) throws {
            fixture = try CloudFileRoutingTests.fixture(localPane: true)
            let services = fixture.services, daemon = fixture.pane.daemon
            let identity = DaemonIdentity(capabilities: ["page-tabs-v1", "page-tab-route-v1", DaemonCapability.conversationTabSplit.rawValue,
                                                         DaemonCapability.splitClientKeys.rawValue], generation: "new-phone-pane")
            daemon.store.noteHandshake(identity)
            daemon.store.connectionState = .connected(identity)
            folder = FileManager.default.temporaryDirectory.appending(path: "new-phone-pane-\(UUID().uuidString)")
            page = PhonePageTab(phones: PhoneService(backend: ListedPhones(listed: devices), recordings: folder.appending(path: "recordings"),
                                                     scratch: folder.appending(path: "scratch")))
            services.pages.register(page)
            services.pages.createStoreTab = { [unowned self] _, _, page, route, _, split in
                made.append((page, route, split))
                return (PageTabCreated(key: "phone-tab-\(made.count)", surface: SurfaceID(rawValue: UInt64(90 + made.count))), nil)
            }
            PhoneHandlers.bindNewPhonePane(into: services.registry, context: AppActionContext(services: services), page: page)
        }

        func close() {
            fixture.close()
            try? FileManager.default.removeItem(at: folder)
        }

        /// Runs New Phone Pane on the fixture's pane and waits for its work; its failure, if any.
        func run(device: String? = nil, origin: ActionOrigin = .user) async -> ActionWorkFailure? {
            var invocation = ActionInvocation(target: ActionTargetRef(kind: .pane, id: fixture.pane.paneKey), origin: origin)
            if let device { invocation.arguments["device"] = .string(device) }
            let registry = fixture.services.registry
            var performed = false
            let work = registry.capturingWork { performed = registry.perform("palette.newSimulatorPane", invocation: invocation) }
            #expect(performed)
            for task in work { if let failure = await task.value { return failure } }
            return nil
        }
    }

    @Test func newPhonePaneOpensAPhoneTabInANewSplitEvenWithOneOpen() async throws {
        let harness = try Harness([])
        defer { harness.close() }
        // A phone tab is open already (as `phone.show` opens it, in the pane).
        _ = try #require(harness.fixture.services.pages.openStoreTab(.phone, in: harness.fixture.pane, window: harness.fixture.controller, focus: false))
        try await PasswordManagerRouteTests.until({ harness.made.count == 1 }, report: { "the first phone tab was not created" })
        #expect(harness.made[0].split == nil)

        #expect(await harness.run() == nil)
        try await PasswordManagerRouteTests.until({ harness.made.count == 2 }, report: { "New Phone Pane made no phone tab: it reused the open one" })
        #expect(harness.made[1].page == InternalPageID.phone.rawValue)
        #expect(harness.made[1].split?.direction == .right, "the new phone tab must open in a new split, not in the focused pane")
    }

    /// `device` by id or by name: the new pane's tab shows that phone, not the default pick (a simulator).
    @Test func aNamedPhoneOpensInTheNewPane() async throws {
        for named in ["dev:DEV-1", "Foldable"] {
            let harness = try Harness([Self.simulator, Self.iPhone])
            defer { harness.close() }
            #expect(await harness.run(device: named) == nil)
            try await PasswordManagerRouteTests.until({ harness.made.count == 1 }, report: { "no phone tab for \(named)" })
            #expect(harness.made[0].route == Self.iPhone.id.description, "\(named) opened \(harness.made[0].route ?? "the default phone")")
            #expect(harness.made[0].split?.direction == .right)
        }
    }

    /// A phone a tab in the window already shows is not opened in a second pane.
    @Test func aPhoneTheWindowShowsIsNotOpenedTwice() async throws {
        let harness = try Harness([Self.simulator, Self.iPhone])
        defer { harness.close() }
        harness.page.nextDevice = Self.simulator.id
        _ = try #require(harness.fixture.services.pages.openStoreTab(.phone, in: harness.fixture.pane, window: harness.fixture.controller, focus: false))
        try await PasswordManagerRouteTests.until({ harness.made.count == 1 }, report: { "the first phone tab was not created" })
        #expect(harness.page.key(showing: Self.simulator.id) != nil)

        #expect(await harness.run(device: Self.simulator.id.description, origin: .mcp) == nil)
        for _ in 0..<20 { await Task.yield() }
        #expect(harness.made.count == 1, "a second pane opened on the phone the window shows")
    }

    /// An agent's pane on a real iPhone is asked like `phone.show`: with iPhone Use off it is refused and nothing opens,
    /// while the person's own run opens it.
    @Test func anAgentsRealPhonePaneAsksIPhoneUse() async throws {
        let harness = try Harness([Self.simulator, Self.iPhone])
        defer { harness.close() }
        harness.page.phones.iPhoneUse.mode = { .off }
        let refused = await harness.run(device: Self.iPhone.id.description, origin: .mcp)
        #expect(refused != nil, "an agent opened a real iPhone's pane with iPhone Use off")
        #expect(harness.made.isEmpty)

        #expect(await harness.run(device: Self.iPhone.id.description, origin: .user) == nil)
        try await PasswordManagerRouteTests.until({ harness.made.count == 1 }, report: { "the person's own run opened nothing" })
    }
}

/// A Mac that lists `listed` and does nothing else.
private struct ListedPhones: PhoneBackend {
    struct Absent: Error {}
    let listed: [PhoneDevice]
    func devices() async throws -> [PhoneDevice] { listed }
    func capabilities(for device: PhoneDevice) -> PhoneCapabilities { [] }
    func boot(_ id: PhoneDeviceID) async throws { throw Absent() }
    func shutdown(_ id: PhoneDeviceID) async throws { throw Absent() }
    func screenshot(_ id: PhoneDeviceID, to file: URL) async throws { throw Absent() }
    func startVideo(_ id: PhoneDeviceID, to file: URL) async throws -> any PhoneRunningCommand { throw Absent() }
    func startLog(_ id: PhoneDeviceID, to file: URL) async throws -> (any PhoneRunningCommand)? { nil }
    func send(_ input: PhoneInput, to id: PhoneDeviceID) async throws { throw Absent() }
}
