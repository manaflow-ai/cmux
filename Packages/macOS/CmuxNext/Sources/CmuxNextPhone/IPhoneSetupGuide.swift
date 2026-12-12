import Foundation

/// The iPhone Use setup guide (Set Up iPhone Use, `phone.setupGuide`): the four ways cmux can drive an iPhone as
/// alternatives, lowest setup first (Simulator, iPhone Mirroring, Bluetooth, Developer), each with its live
/// readiness for the phone shown, the steps that remain, and the Mac-side step the guide can do itself. Built from
/// the drivers' own readiness (``IPhoneDriverRegistry/refreshReadiness(_:)``): the step a driver reports is the
/// current one, the steps before it are done. The view only draws this.
public struct IPhoneSetupGuide: Sendable, Hashable {
    /// One way to drive an iPhone, in the guide's order (least setup first).
    public enum Way: String, Sendable, Hashable, CaseIterable {
        case simulator, mirroring, bluetooth, xctest

        /// The real-iPhone driver behind this way; nil for the simulator.
        public var driver: IPhoneDriverKind? { IPhoneDriverKind(rawValue: rawValue) }
    }

    public enum State: Sendable, Hashable {
        /// Set up for this phone (the simulator always is).
        case ready
        /// Set up, and the driver cmux uses for this phone now.
        case active
        case needsSetup
        /// It can't drive this phone on this Mac (why, one sentence).
        case unavailable(String)
        /// No real iPhone is connected, so there is nothing to check yet.
        case noPhone
    }

    public struct Step: Sendable, Hashable {
        public enum State: Sendable, Hashable { case done, current, todo }
        public let text: String
        public let state: State
    }

    /// A step the guide can do on the Mac for the person (a button).
    public enum MacStep: String, Sendable, Hashable {
        /// Opens Computer Use setup: the helper that holds the grants these drivers use.
        case setUpComputerUse
        case openScreenRecording
        case openBluetoothPrivacy
        /// Opens Apple's iPhone Mirroring app (its one-time setup).
        case openMirroring
        /// Starts this Mac's Bluetooth keyboard and pointer, so the iPhone can pair with it.
        case startPairing
        /// Installs and starts the cmux driver app on the iPhone (the xctest driver's own start).
        case installDriver
    }

    public struct Section: Sendable, Hashable {
        public let way: Way
        public let state: State
        public let steps: [Step]
        /// A note that is always true of this way (Mirroring keeps the phone locked; Bluetooth needs AssistiveTouch).
        public let note: String?
        /// The Mac-side step for the current step, when there is one.
        public let action: MacStep?
        /// The person picked this driver (`iphoneUse.driver`).
        public let chosen: Bool

        public var isReady: Bool { state == .ready || state == .active }
    }

    /// The real iPhone the guide is for; nil when none is connected.
    public let phoneName: String?
    public let setting: IPhoneDriverSetting
    public let sections: [Section]

    public init(phoneName: String?, setting: IPhoneDriverSetting, sections: [Section]) {
        self.phoneName = phoneName
        self.setting = setting
        self.sections = sections
    }

    /// For agents (tool errors, `phone.status`): where the person sets a driver up. Not localized: agents read it.
    public static let agentPointer =
        "The person can set one up in cmux with Set Up iPhone Use (the phone tab's link, Settings > Computer Use > iPhone Use, or `cmux phone setup`); the steps on the phone are theirs."

    /// The guide for `phone` (nil: no real iPhone) from its drivers' `readiness` and the person's `setting`.
    public static func make(phone: PhoneDevice?, readiness: [IPhoneDriverKind: IPhoneDriverReadiness],
                            setting: IPhoneDriverSetting) -> IPhoneSetupGuide {
        let real = phone?.mode == .device ? phone : nil
        let active = real == nil ? nil : IPhoneDriverPlan.make(named: nil, setting: setting).active(readiness)
        let sections = Way.allCases.map { way -> Section in
            guard let driver = way.driver else {
                return Section(way: way, state: .ready, steps: [], note: nil, action: nil, chosen: false)
            }
            let chosen = setting.pinned == driver
            let list = steps(driver)
            guard real != nil else {
                return Section(way: way, state: .noPhone, steps: list.map { Step(text: $0.text, state: .todo) },
                               note: note(driver), action: nil, chosen: chosen)
            }
            switch readiness[driver] {
            case .ready?:
                return Section(way: way, state: active == driver ? .active : .ready,
                               steps: list.map { Step(text: $0.text, state: .done) }, note: note(driver), action: nil, chosen: chosen)
            case .needsSetup(let step)?:
                return blocked(way, driver, list, at: step, chosen: chosen)
            case .unavailable(let why)?:
                // A helper that is off is a Mac-side step, not a dead end.
                if list.contains(where: { $0.matches.contains(why) }) { return blocked(way, driver, list, at: why, chosen: chosen) }
                return Section(way: way, state: .unavailable(why), steps: [], note: nil, action: nil, chosen: chosen)
            case nil:
                return Section(way: way, state: .unavailable(IPhoneSetupStrings.notInThisBuild), steps: [], note: nil,
                               action: nil, chosen: chosen)
            }
        }
        return IPhoneSetupGuide(phoneName: real?.name, setting: setting, sections: sections)
    }

    /// A failed step as one short sentence for the person (``PhoneErrorCopy``); the detail goes to the log.
    public static func sentence(for error: any Error) -> String { PhoneErrorCopy.forPerson(error) }

    /// Whether the phone tab offers the guide for `phone`: a real iPhone none of whose drivers is ready (read at
    /// least once, so a phone still being checked shows nothing).
    public static func offers(phone: PhoneDevice?, readiness: [IPhoneDriverKind: IPhoneDriverReadiness]) -> Bool {
        phone?.mode == .device && !readiness.isEmpty && !readiness.values.contains(.ready)
    }

    /// One step of a driver's setup: the guide's words, the driver's readiness sentences it stands for, and the
    /// Mac-side step for it.
    struct Known {
        let text: String
        let matches: Set<String>
        let action: MacStep?
    }

    static func blocked(_ way: Way, _ driver: IPhoneDriverKind, _ list: [Known], at step: String, chosen: Bool) -> Section {
        var shown: [Step]
        var action: MacStep?
        if let index = list.firstIndex(where: { $0.matches.contains(step) }) {
            shown = list.enumerated().map { offset, known in
                Step(text: known.text, state: offset < index ? .done : offset == index ? .current : .todo)
            }
            action = list[index].action
        } else {
            // A step this guide has no line for: shown as the driver said it, first.
            shown = [Step(text: step, state: .current)] + list.map { Step(text: $0.text, state: .todo) }
        }
        return Section(way: way, state: .needsSetup, steps: shown, note: note(driver), action: action, chosen: chosen)
    }

    /// Each driver's setup in the order its readiness checks it.
    static func steps(_ driver: IPhoneDriverKind) -> [Known] {
        typealias S = IPhoneSetupStrings
        switch driver {
        case .mirroring:
            return [
                Known(text: S.computerUse, matches: [MirroringStrings.helperOff], action: .setUpComputerUse),
                Known(text: S.mirroringPermission, matches: [MirroringStrings.permission], action: .openScreenRecording),
                Known(text: S.mirroringConnect, matches: [MirroringStrings.open, MirroringStrings.connect], action: .openMirroring),
            ]
        case .bluetooth:
            return [
                Known(text: S.computerUse, matches: [BluetoothStrings.helperOff], action: .setUpComputerUse),
                Known(text: S.bluetoothPermission, matches: [BluetoothStrings.permission], action: .openBluetoothPrivacy),
                Known(text: S.cableAndTrust, matches: [BluetoothStrings.connectCable], action: nil),
                Known(text: S.bluetoothPair, matches: [BluetoothStrings.pair], action: .startPairing),
            ]
        case .xctest:
            return [
                Known(text: S.cable, matches: [XCTestSetupStep.notConnected], action: nil),
                Known(text: S.developerMode, matches: [XCTestSetupStep.developerMode], action: nil),
                Known(text: S.trustMac, matches: [XCTestSetupStep.trustMac], action: nil),
                Known(text: S.installDriver, matches: [XCTestSetupStep.installDriver], action: .installDriver),
                // Starting the driver again is how these are checked (they come from its last start).
                Known(text: S.trustDeveloper, matches: [XCTestSetupStep.trustDeveloper], action: .installDriver),
                Known(text: S.uiAutomation, matches: [XCTestSetupStep.automation, XCTestSetupStep.unlock], action: .installDriver),
            ]
        }
    }

    static func note(_ driver: IPhoneDriverKind) -> String? {
        switch driver {
        case .mirroring: IPhoneSetupStrings.mirroringNote
        case .bluetooth: IPhoneSetupStrings.assistiveTouch
        case .xctest: nil
        }
    }
}
