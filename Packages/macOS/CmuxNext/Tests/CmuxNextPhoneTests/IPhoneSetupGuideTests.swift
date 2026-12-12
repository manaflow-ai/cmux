import Foundation
import Testing
@testable import CmuxNextPhone

/// Set Up iPhone: the Bluetooth onboarding's checklist in the person's order (cable and Trust, Bluetooth, Pair,
/// AssistiveTouch), each step done by its own fact, one current step with its buttons, Try It when every step is done,
/// and when the phone tab offers the guide.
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

    typealias Facts = IPhoneSetupGuide.Facts

    static func guide(_ readiness: IPhoneDriverReadiness?, trusted: Bool? = true, mac: Bool? = true,
                      phone: PhoneDevice? = phone, pairing: Bool = false, pointer: IPhoneSetupGuide.PointerCheck = .untested,
                      setting: IPhoneDriverSetting = .default) -> IPhoneSetupGuide {
        IPhoneSetupGuide.make(Facts(phone: phone, trusted: trusted, readiness: readiness, macBluetoothOn: mac, pairing: pairing,
                                    pointer: pointer, setting: setting, macName: "Aziz’s MacBook Pro"))
    }

    static func states(_ guide: IPhoneSetupGuide) -> [IPhoneSetupGuide.Step.State] { guide.steps.map(\.state) }

    @Test func theStepsGoInTheOrderThePersonDoesThem() {
        let guide = Self.guide(nil)
        #expect(guide.steps.map(\.id) == [.cableAndTrust, .allowBluetooth, .pair, .assistiveTouch])
        #expect(guide.phoneName == "Aziz’s iPhone" && guide.macName == "Aziz’s MacBook Pro")
        #expect(guide.otherDriver == nil)
    }

    @Test func untilTheFirstLookItSaysLookingNotNoPhone() {
        let guide = IPhoneSetupGuide.make(Facts(phone: nil, looked: false))
        #expect(guide.overall == .looking)
        #expect(guide.current?.id == .cableAndTrust && guide.current?.actions == [])
    }

    @Test func withNoRealPhoneTheCableStepIsCurrent() {
        for device in [nil, Self.simulator] as [PhoneDevice?] {
            let guide = Self.guide(nil, phone: device)
            #expect(guide.phoneName == nil)
            #expect(guide.overall == .noPhone)
            #expect(Self.states(guide) == [.current, .todo, .todo, .todo])
        }
    }

    @Test func aPhoneThatHasNotTrustedThisMacShowsByNameOnTheCableStep() {
        // The helper is off too: the phone's name still shows, and the cable step comes first.
        let guide = Self.guide(.unavailable(BluetoothStrings.helperOff), trusted: false)
        #expect(guide.phoneName == "Aziz’s iPhone")
        #expect(guide.overall == .settingUp)
        #expect(Self.states(guide) == [.current, .todo, .todo, .todo])
    }

    @Test func aTrustedPhoneWithoutBluetoothAsksForItOnce() {
        let guide = Self.guide(.needsSetup(BluetoothStrings.permission))
        #expect(Self.states(guide) == [.done, .current, .todo, .todo])
        #expect(guide.current?.actions == [.allowBluetooth])
        // The helper isn't running: the same step and button title; the button starts the helper.
        #expect(Self.guide(.unavailable(BluetoothStrings.helperOff)).current?.actions == [.startBluetoothHelper])
    }

    @Test func pairingStartsOnTheMacThenWaitsForThePhone() {
        let guide = Self.guide(.needsSetup(BluetoothStrings.pair))
        #expect(Self.states(guide) == [.done, .done, .current, .todo])
        #expect(guide.current?.actions == [.startPairing] && guide.current?.note == nil)
        let waiting = Self.guide(.needsSetup(BluetoothStrings.pair), pairing: true)
        #expect(waiting.current?.actions == [] && waiting.current?.note == .waitingForPair)
    }

    @Test func aPhonePairedEarlierSkipsToAssistiveTouch() {
        let guide = Self.guide(.ready)
        #expect(Self.states(guide) == [.done, .done, .done, .current])
        #expect(guide.current?.actions == [.testPointer])
        #expect(guide.overall == .settingUp)
    }

    @Test func thePointerTestAsksThePersonAndTheirAnswerFinishesTheStep() {
        let asking = Self.guide(.ready, pointer: .asking)
        #expect(asking.current?.note == .askPointer && asking.current?.actions == [.pointerSeen, .pointerNotSeen])
        let notSeen = Self.guide(.ready, pointer: .notSeen)
        #expect(notSeen.current?.note == .noPointer && notSeen.current?.actions == [.testPointer])
        let seen = Self.guide(.ready, pointer: .seen)
        #expect(seen.overall == .ready)
        #expect(Self.states(seen) == [.done, .done, .done, .done])
        #expect(seen.current == nil)
    }

    @Test func aMacWithBluetoothOffSaysSoOnTheBluetoothSteps() {
        let guide = Self.guide(.unavailable(BluetoothStrings.unavailable), mac: false)
        #expect(guide.overall == .settingUp)
        #expect(guide.current?.id == .allowBluetooth)
        #expect(guide.current?.note == .macBluetoothOff && guide.current?.actions == [.openBluetooth])
        let pairing = Self.guide(.needsSetup(BluetoothStrings.pair), mac: false)
        #expect(pairing.current?.id == .pair && pairing.current?.actions == [.openBluetooth])
    }

    @Test func aMacThatCantDoBluetoothSaysWhy() {
        let guide = Self.guide(.unavailable(BluetoothStrings.unavailable), mac: true)
        #expect(guide.overall == .unavailable(BluetoothStrings.unavailable))
        #expect(guide.current == nil)
    }

    @Test func exactlyOneStepIsCurrentWhileSettingUp() {
        let readiness: [IPhoneDriverReadiness?] = [nil, .ready, .needsSetup(BluetoothStrings.pair), .needsSetup(BluetoothStrings.permission),
                                                   .needsSetup(BluetoothStrings.connectCable), .unavailable(BluetoothStrings.helperOff)]
        for value in readiness {
            for trusted in [true, false] as [Bool?] {
                let guide = Self.guide(value, trusted: trusted)
                guard guide.overall == .settingUp else { continue }
                #expect(guide.steps.filter { $0.state == .current }.count == 1)
                #expect(guide.steps.filter { $0.state != .current }.allSatisfy { $0.actions.isEmpty })
            }
        }
    }

    @Test func aDevelopmentDriverInTheSettingIsNamed() {
        #expect(Self.guide(nil, setting: .xctest).otherDriver == .xctest)
        #expect(Self.guide(nil, setting: .mirroring).otherDriver == .mirroring)
        #expect(Self.guide(nil, setting: .auto).otherDriver == nil)
        #expect(Self.guide(nil, setting: .bluetooth).otherDriver == nil)
    }

    @Test func anUnknownReadinessSentenceIsNoStep() {
        #expect(IPhoneSetupGuide.stepID("Something new.") == nil)
    }

    @Test func thePersonsCopyNamesNoInternalParts() {
        let copy = [BluetoothStrings.permission, BluetoothStrings.helperOff, BluetoothStrings.pair, IPhoneSetupStrings.intro]
            + IPhoneSetupGuide.StepID.allCases.flatMap { [IPhoneSetupStrings.title($0), IPhoneSetupStrings.detail($0, macName: "Mac")] }
        for line in copy {
            #expect(!line.contains("Computer Use") && !line.contains("cmux Remote"), Comment(rawValue: line))
        }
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
        #expect(IPhoneSetupGuide.agentPointer.contains("Settings > iPhone Use"))
        #expect(!IPhoneSetupGuide.agentPointer.contains("Computer Use"))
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
