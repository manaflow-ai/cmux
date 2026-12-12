import Foundation
import Testing
@testable import CmuxNextPhone

/// Set Up iPhone Use: the guide's three real-iPhone ways in order (no simulator section: Computer Use drives those), each section's state and steps from the drivers' readiness,
/// the Mac-side step it offers, the driver in use, and when the phone tab offers it.
@Suite struct IPhoneSetupGuideTests {
    static let phone = PhoneDevice(id: PhoneDeviceID(mode: .device, raw: "DEV-1"), name: "Aziz’s iPhone", model: "iPhone17,4",
                                   osVersion: "27.2", state: .ready)
    static let simulator = PhoneDevice(id: PhoneDeviceID(mode: .simulator, raw: "SIM-1"), name: "iPhone 17", model: "iPhone",
                                       osVersion: "27.0", state: .ready)
    static let noneReady: [IPhoneDriverKind: IPhoneDriverReadiness] = [
        .xctest: .needsSetup(XCTestSetupStep.developerMode),
        .bluetooth: .needsSetup(BluetoothStrings.pair),
        .mirroring: .needsSetup(MirroringStrings.open),
    ]

    func section(_ guide: IPhoneSetupGuide, _ way: IPhoneSetupGuide.Way) throws -> IPhoneSetupGuide.Section {
        try #require(guide.sections.first { $0.way == way })
    }

    @Test func theWaysGoLeastSetupFirst() {
        let guide = IPhoneSetupGuide.make(phone: Self.phone, readiness: Self.noneReady, setting: .auto)
        #expect(guide.sections.map(\.way) == [.mirroring, .bluetooth, .xctest])
        #expect(guide.phoneName == "Aziz’s iPhone")
    }

    @Test func noneReadyShowsEachWaysCurrentStepWithTheStepsBeforeItDone() throws {
        let guide = IPhoneSetupGuide.make(phone: Self.phone, readiness: Self.noneReady, setting: .auto)
        let developer = try section(guide, .xctest)
        #expect(developer.state == .needsSetup)
        #expect(developer.steps.map(\.state) == [.done, .current, .todo, .todo, .todo, .todo])
        #expect(developer.action == nil, "Developer Mode is a step on the phone")
        let bluetooth = try section(guide, .bluetooth)
        #expect(bluetooth.steps.map(\.state) == [.done, .done, .done, .current])
        #expect(bluetooth.action == .startPairing)
        #expect(bluetooth.note != nil, "AssistiveTouch")
        let mirroring = try section(guide, .mirroring)
        #expect(mirroring.steps.map(\.state) == [.done, .done, .current])
        #expect(mirroring.action == .openMirroring)
    }

    @Test(arguments: [
        (XCTestSetupStep.notConnected, 0, nil),
        (XCTestSetupStep.trustMac, 2, nil),
        (XCTestSetupStep.installDriver, 3, IPhoneSetupGuide.MacStep.installDriver),
        (XCTestSetupStep.trustDeveloper, 4, IPhoneSetupGuide.MacStep.installDriver),
        (XCTestSetupStep.automation, 5, IPhoneSetupGuide.MacStep.installDriver),
    ] as [(String, Int, IPhoneSetupGuide.MacStep?)])
    func eachDeveloperStepMapsToItsLine(_ step: String, _ index: Int, _ action: IPhoneSetupGuide.MacStep?) throws {
        let guide = IPhoneSetupGuide.make(phone: Self.phone, readiness: [.xctest: .needsSetup(step)], setting: .auto)
        let developer = try section(guide, .xctest)
        #expect(developer.steps.firstIndex { $0.state == .current } == index)
        #expect(developer.action == action)
    }

    @Test func aHelperThatIsOffIsAMacStepNotADeadEnd() throws {
        let guide = IPhoneSetupGuide.make(phone: Self.phone, readiness: [
            .bluetooth: .unavailable(BluetoothStrings.helperOff), .mirroring: .needsSetup(MirroringStrings.permission),
        ], setting: .auto)
        let bluetooth = try section(guide, .bluetooth)
        #expect(bluetooth.state == .needsSetup)
        #expect(bluetooth.action == .setUpComputerUse)
        #expect(try section(guide, .mirroring).action == .openScreenRecording)
    }

    @Test func aWayThatCanNeverWorkSaysWhy() throws {
        let guide = IPhoneSetupGuide.make(phone: Self.phone, readiness: [
            .bluetooth: .unavailable(BluetoothStrings.unavailable), .mirroring: .unavailable(MirroringStrings.otherPhone),
        ], setting: .auto)
        #expect(try section(guide, .bluetooth).state == .unavailable(BluetoothStrings.unavailable))
        #expect(try section(guide, .mirroring).state == .unavailable(MirroringStrings.otherPhone))
        #expect(try section(guide, .bluetooth).steps.isEmpty)
    }

    @Test func aStepTheGuideDoesNotKnowIsShownAsTheDriverSaidIt() throws {
        let guide = IPhoneSetupGuide.make(phone: Self.phone, readiness: [.mirroring: .needsSetup("Something new.")], setting: .auto)
        let mirroring = try section(guide, .mirroring)
        #expect(mirroring.steps.first == IPhoneSetupGuide.Step(text: "Something new.", state: .current))
    }

    @Test func allReadyMarksTheFirstReadyInOrderAsInUse() throws {
        let all: [IPhoneDriverKind: IPhoneDriverReadiness] = [.xctest: .ready, .bluetooth: .ready, .mirroring: .ready]
        let guide = IPhoneSetupGuide.make(phone: Self.phone, readiness: all, setting: .auto)
        #expect(try section(guide, .xctest).state == .active)
        #expect(try section(guide, .bluetooth).state == .ready)
        #expect(try section(guide, .mirroring).state == .ready)
        #expect(guide.sections.allSatisfy { $0.isReady })
    }

    @Test func aChosenDriverIsInUseOnlyWhenItIsReady() throws {
        let some: [IPhoneDriverKind: IPhoneDriverReadiness] = [.xctest: .ready, .bluetooth: .needsSetup(BluetoothStrings.pair), .mirroring: .ready]
        let guide = IPhoneSetupGuide.make(phone: Self.phone, readiness: some, setting: .mirroring)
        #expect(try section(guide, .mirroring).state == .active)
        #expect(try section(guide, .mirroring).chosen)
        #expect(try section(guide, .xctest).state == .ready)
        let pinnedNotReady = IPhoneSetupGuide.make(phone: Self.phone, readiness: some, setting: .bluetooth)
        #expect(!pinnedNotReady.sections.contains { $0.state == .active }, "a chosen driver that is not ready drives nothing")
    }

    @Test func withNoRealPhoneEveryRealWayWaitsForOne() {
        for device in [nil, Self.simulator] as [PhoneDevice?] {
            let guide = IPhoneSetupGuide.make(phone: device, readiness: Self.noneReady, setting: .auto)
            #expect(guide.phoneName == nil)
            #expect(guide.sections.count == 3)
            #expect(guide.sections.allSatisfy { $0.state == .noPhone && $0.action == nil })
        }
    }

    @Test func theTabOffersTheGuideOnlyForARealPhoneNoDriverDrives() {
        #expect(IPhoneSetupGuide.offers(phone: Self.phone, readiness: Self.noneReady))
        #expect(!IPhoneSetupGuide.offers(phone: Self.phone, readiness: [:]), "not read yet")
        #expect(!IPhoneSetupGuide.offers(phone: Self.phone, readiness: [.mirroring: .ready]))
        #expect(!IPhoneSetupGuide.offers(phone: Self.simulator, readiness: Self.noneReady))
        #expect(!IPhoneSetupGuide.offers(phone: nil, readiness: Self.noneReady))
    }
}

/// `iphoneUse.driver` on the registry: an agent's named driver wins, then the setting, else the first ready one.
@Suite struct IPhoneDriverPlanTests {
    @Test func automaticTriesEveryDriverInOrder() {
        let plan = IPhoneDriverPlan.make(named: nil, setting: .auto)
        #expect(plan.order == [.xctest, .bluetooth, .mirroring])
        #expect(!plan.pinned && plan.kind == nil && plan.source == .auto)
    }

    @Test(arguments: [IPhoneDriverSetting.xctest, .bluetooth, .mirroring])
    func theSettingPinsItsDriver(_ setting: IPhoneDriverSetting) {
        let plan = IPhoneDriverPlan.make(named: nil, setting: setting)
        #expect(plan.kind == setting.pinned)
        #expect(plan.source == .setting)
    }

    @Test func aNamedDriverWins() {
        let plan = IPhoneDriverPlan.make(named: .bluetooth, setting: .xctest)
        #expect(plan.kind == .bluetooth && plan.source == .named)
    }

    @Test func theRegistryRoutesToThePersonsDriver() async throws {
        let registry = IPhoneDriverRegistry(allowingUnofferedDrivers: true)
        let xctest = FakeIPhoneDriver(.xctest), mirroring = FakeIPhoneDriver(.mirroring)
        registry.register(xctest)
        registry.register(mirroring)
        let backend = XcodePhoneBackend(runner: FakePhoneRunner(), drivers: registry)
        let phone = PhoneDeviceID(mode: .device, raw: "DEV-1")
        registry.setting = .mirroring
        try await backend.send(.tap(PhonePoint(x: 1, y: 2)), to: phone)
        #expect(mirroring.sent.count == 1 && xctest.sent.isEmpty)
        await registry.refreshReadiness("DEV-1")
        #expect(registry.activeDriver("DEV-1") == .mirroring)
        // The agent's own `driver` still wins over the setting.
        registry.prefer(.xctest, for: "DEV-1")
        try await backend.send(.tap(PhonePoint(x: 1, y: 2)), to: phone)
        #expect(xctest.sent.count == 1)
        registry.prefer(nil, for: "DEV-1")
        registry.setting = .auto
        #expect(registry.activeDriver("DEV-1") == .xctest)
    }

    @Test func aPinnedDriverThatIsNotReadyNamesItsStepAndTheGuide() async {
        let registry = IPhoneDriverRegistry(allowingUnofferedDrivers: true)
        registry.register(FakeIPhoneDriver(.xctest))
        registry.register(FakeIPhoneDriver(.bluetooth, readiness: .needsSetup("Pair it.")))
        registry.setting = .bluetooth
        let backend = XcodePhoneBackend(runner: FakePhoneRunner(), drivers: registry)
        do {
            try await backend.send(.tap(PhonePoint(x: 1, y: 1)), to: PhoneDeviceID(mode: .device, raw: "DEV-1"))
            Issue.record("a pinned driver that is not ready must not fall back")
        } catch let error as PhoneError {
            #expect(error == .driverNotReady(kind: .bluetooth, why: .needsSetup("Pair it.")))
            #expect(error.description.contains("Set Up iPhone Use"))
        } catch {
            Issue.record("unexpected \(error)")
        }
    }
}
