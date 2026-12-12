import Foundation
import Testing
@testable import CmuxNextPhone

/// Set Up iPhone: the Bluetooth onboarding's checklist from the Bluetooth driver's readiness and this Mac's Bluetooth,
/// the current step and the Mac-side button it offers, Try It when ready, and when the phone tab offers the guide.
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

    static func guide(_ readiness: IPhoneDriverReadiness?, mac: Bool? = true, phone: PhoneDevice? = phone,
                      setting: IPhoneDriverSetting = .default) -> IPhoneSetupGuide {
        IPhoneSetupGuide.make(phone: phone, readiness: readiness, macBluetoothOn: mac, setting: setting, macName: "Aziz’s MacBook Pro")
    }

    static func current(_ guide: IPhoneSetupGuide) -> IPhoneSetupGuide.Step? { guide.steps.first { $0.state == .current } }

    @Test func theStepsFollowTheDriversChecks() {
        let guide = Self.guide(nil)
        #expect(guide.steps.map(\.id) == [.bluetoothOn, .allowBluetooth, .cableAndTrust, .pair, .assistiveTouch])
        #expect(guide.phoneName == "Aziz’s iPhone" && guide.macName == "Aziz’s MacBook Pro")
        #expect(guide.otherDriver == nil)
    }

    @Test(arguments: [
        (.needsSetup(BluetoothStrings.permission), .allowBluetooth, .allowBluetooth),
        (.unavailable(BluetoothStrings.helperOff), .allowBluetooth, .setUpComputerUse),
        (.needsSetup(BluetoothStrings.connectCable), .cableAndTrust, nil),
        (.needsSetup(BluetoothStrings.pair), .pair, .startPairing),
    ] as [(IPhoneDriverReadiness, IPhoneSetupGuide.StepID, IPhoneSetupGuide.MacStep?)])
    func eachReadinessIsItsStepWithTheStepsBeforeItDone(_ readiness: IPhoneDriverReadiness, _ id: IPhoneSetupGuide.StepID,
                                                       _ action: IPhoneSetupGuide.MacStep?) throws {
        let guide = Self.guide(readiness)
        #expect(guide.overall == .settingUp)
        let step = try #require(Self.current(guide))
        #expect(step.id == id)
        #expect(step.action == action)
        let index = try #require(guide.steps.firstIndex { $0.id == id })
        #expect(guide.steps[..<index].allSatisfy { $0.state == .done })
        #expect(guide.steps[(index + 1)...].allSatisfy { $0.state == .todo && $0.action == nil })
    }

    @Test func readyIsTryItWithAssistiveTouchLeftToCheck() throws {
        let guide = Self.guide(.ready)
        #expect(guide.overall == .ready)
        let step = try #require(Self.current(guide))
        #expect(step.id == .assistiveTouch && step.action == .tryIt)
        #expect(guide.steps.dropLast().allSatisfy { $0.state == .done })
    }

    @Test func aMacWithBluetoothOffStartsThere() throws {
        for readiness in [nil, .ready, .needsSetup(BluetoothStrings.pair)] as [IPhoneDriverReadiness?] {
            let step = try #require(Self.current(Self.guide(readiness, mac: false)))
            #expect(step.id == .bluetoothOn && step.action == .openBluetooth)
        }
    }

    @Test func notReadYetWaitsOnTheFirstStepItCantKnowDone() throws {
        #expect(try #require(Self.current(Self.guide(nil, mac: true))).id == .allowBluetooth)
        #expect(try #require(Self.current(Self.guide(nil, mac: nil))).id == .bluetoothOn)
    }

    @Test func aMacThatCantDoBluetoothSaysWhy() throws {
        let guide = Self.guide(.unavailable(BluetoothStrings.unavailable), mac: true)
        #expect(guide.overall == .unavailable(BluetoothStrings.unavailable))
        // With the Mac's Bluetooth unknown, the same sentence most likely means it is off: the first step, not a dead end.
        let unknown = Self.guide(.unavailable(BluetoothStrings.unavailable), mac: nil)
        #expect(unknown.overall == .settingUp)
        #expect(try #require(Self.current(unknown)).action == .openBluetooth)
    }

    @Test func withNoRealPhoneTheGuideWaitsForOne() {
        for device in [nil, Self.simulator] as [PhoneDevice?] {
            let guide = Self.guide(nil, phone: device)
            #expect(guide.phoneName == nil)
            #expect(guide.overall == .noPhone)
        }
    }

    @Test func aDevelopmentDriverInTheSettingIsNamed() {
        #expect(Self.guide(nil, setting: .xctest).otherDriver == .xctest)
        #expect(Self.guide(nil, setting: .mirroring).otherDriver == .mirroring)
        #expect(Self.guide(nil, setting: .auto).otherDriver == nil)
        #expect(Self.guide(nil, setting: .bluetooth).otherDriver == nil)
    }

    @Test func anUnknownReadinessSentenceIsTheFirstStep() {
        #expect(IPhoneSetupGuide.stepID("Something new.") == .bluetoothOn)
    }

    @Test func theMacsBluetoothIsReadFromItsPreferences() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func write(_ plist: [String: Any]) throws -> URL {
            let url = dir.appending(path: "\(UUID().uuidString).plist")
            try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0).write(to: url)
            return url
        }
        #expect(IPhoneSetupGuide.readMacBluetoothOn(file: try write(["ControllerPowerState": 1])) == true)
        #expect(IPhoneSetupGuide.readMacBluetoothOn(file: try write(["ControllerPowerState": 0])) == false)
        #expect(IPhoneSetupGuide.readMacBluetoothOn(file: try write([:])) == nil)
        #expect(IPhoneSetupGuide.readMacBluetoothOn(file: dir.appending(path: "missing.plist")) == nil)
    }

    @Test func theTabOffersTheGuideOnlyForARealPhoneNoDriverDrives() {
        #expect(IPhoneSetupGuide.offers(phone: Self.phone, readiness: Self.noneReady))
        #expect(!IPhoneSetupGuide.offers(phone: Self.phone, readiness: [:]), "not read yet")
        #expect(!IPhoneSetupGuide.offers(phone: Self.phone, readiness: [.bluetooth: .ready]))
        #expect(!IPhoneSetupGuide.offers(phone: Self.simulator, readiness: Self.noneReady))
        #expect(!IPhoneSetupGuide.offers(phone: nil, readiness: Self.noneReady))
    }

    @Test func agentsAreToldWhereThePersonSetsItUp() {
        #expect(IPhoneSetupGuide.agentPointer.contains("Set Up iPhone"))
        #expect(IPhoneSetupGuide.agentPointer.contains("cmux phone setup"))
    }
}

/// `iphoneUse.driver` on the registry: an agent's named driver wins, then the setting, else the first ready one.
@Suite struct IPhoneDriverPlanTests {
    @Test func bluetoothIsTheDefault() {
        #expect(IPhoneDriverSetting.default == .bluetooth)
        let plan = IPhoneDriverPlan.make(named: nil, setting: .default)
        #expect(plan.order == [.bluetooth] && plan.pinned && plan.source == .setting)
    }

    @Test func automaticTriesBluetoothThenTheDevelopmentDrivers() {
        let plan = IPhoneDriverPlan.make(named: nil, setting: .auto)
        #expect(plan.order == [.bluetooth, .xctest, .mirroring])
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
        let registry = IPhoneDriverRegistry()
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
        #expect(registry.activeDriver("DEV-1") == .xctest, "no Bluetooth driver here: auto takes the next ready one")
    }

    @Test func aPinnedDriverThatIsNotReadyNamesItsStepAndTheGuide() async {
        let registry = IPhoneDriverRegistry()
        registry.register(FakeIPhoneDriver(.xctest))
        registry.register(FakeIPhoneDriver(.bluetooth, readiness: .needsSetup("Pair it.")))
        registry.setting = .bluetooth
        let backend = XcodePhoneBackend(runner: FakePhoneRunner(), drivers: registry)
        do {
            try await backend.send(.tap(PhonePoint(x: 1, y: 1)), to: PhoneDeviceID(mode: .device, raw: "DEV-1"))
            Issue.record("a pinned driver that is not ready must not fall back")
        } catch let error as PhoneError {
            #expect(error == .driverNotReady(kind: .bluetooth, why: .needsSetup("Pair it.")))
            #expect(error.description.contains("Set Up iPhone"))
        } catch {
            Issue.record("unexpected \(error)")
        }
    }
}
