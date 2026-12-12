public import CmuxNextWakeups
import CmuxNextCompat
public import Foundation

/// Set Up iPhone (`phone.setupGuide`): the Bluetooth onboarding for one real iPhone (Bluetooth is iPhone Use's way,
/// the owner 2026-12-11; xctest and mirroring stay for development and are not shown). One checklist with live
/// state, built from the Bluetooth driver's own readiness (``IPhoneDriverRegistry/refreshReadiness(_:)``): the step it
/// reports is the current one, the steps before it are done. Then Try It. The view only draws this.
///
/// The order follows the driver's checks (it asks the helper for Bluetooth before it looks for the phone):
/// Bluetooth on (Mac), Bluetooth for cmux (the helper's grant), cable and Trust, Pair, AssistiveTouch.
public struct IPhoneSetupGuide: Sendable, Hashable {
    public enum StepID: String, Sendable, Hashable, CaseIterable {
        case bluetoothOn, allowBluetooth, cableAndTrust, pair, assistiveTouch
    }

    public struct Step: Sendable, Hashable {
        public enum State: Sendable, Hashable { case done, current, todo }
        public let id: StepID
        public let state: State
        /// The Mac-side step the guide does for the person, offered on the current step.
        public let action: MacStep?
    }

    /// A step the guide can do on the Mac (a button).
    public enum MacStep: String, Sendable, Hashable {
        /// Opens System Settings > Bluetooth.
        case openBluetooth
        /// Opens Computer Use setup: the helper that is the Mac's keyboard and pointer is off.
        case setUpComputerUse
        /// Asks the Computer Use helper for Bluetooth (macOS asks once, for the helper; never a second prompt).
        case allowBluetooth
        /// Makes this Mac connectable as a keyboard and pointer (the helper's HID link) and checks again.
        case startPairing
        /// Opens the phone's tab, where a click moves the iPhone's pointer.
        case tryIt
    }

    public enum Overall: Sendable, Hashable {
        /// Set up: Try It.
        case ready
        case settingUp
        /// This Mac can't drive an iPhone over Bluetooth (why, one sentence).
        case unavailable(String)
        /// No real iPhone is connected.
        case noPhone
    }

    /// The real iPhone the guide is for; nil when none is connected.
    public let phoneName: String?
    /// This Mac's name, as the iPhone lists it under Bluetooth > Other Devices.
    public let macName: String
    public let overall: Overall
    public let steps: [Step]
    /// A development driver the setting picked instead of Bluetooth (`iphoneUse.driver`), for one quiet line.
    public let otherDriver: IPhoneDriverKind?

    public init(phoneName: String?, macName: String, overall: Overall, steps: [Step], otherDriver: IPhoneDriverKind?) {
        self.phoneName = phoneName
        self.macName = macName
        self.overall = overall
        self.steps = steps
        self.otherDriver = otherDriver
    }

    /// For agents (tool errors, `phone.status`): where the person sets the phone up. Not localized: agents read it.
    public static let agentPointer =
        "The person can set it up in cmux with Set Up iPhone (the phone tab's link, Settings > Computer Use > iPhone Use, or `cmux phone setup`); the steps on the phone are theirs."

    /// The guide for `phone` (nil: no real iPhone) from the Bluetooth driver's `readiness`. `macBluetoothOn`: whether
    /// this Mac's Bluetooth is on, nil when unknown. `setting`: the person's `iphoneUse.driver`.
    public static func make(phone: PhoneDevice?, readiness: IPhoneDriverReadiness?, macBluetoothOn: Bool?,
                            setting: IPhoneDriverSetting = .default, macName: String) -> IPhoneSetupGuide {
        let real = phone?.mode == .device ? phone : nil
        let other = setting.pinned.flatMap { $0 == .bluetooth ? nil : $0 }
        func guide(_ overall: Overall, current: StepID?) -> IPhoneSetupGuide {
            let index = current.flatMap(StepID.allCases.firstIndex(of:)) ?? StepID.allCases.count
            let steps = StepID.allCases.enumerated().map { offset, id in
                let state: Step.State = offset < index ? .done : offset == index ? .current : .todo
                return Step(id: id, state: state, action: state == .current ? action(id, readiness) : nil)
            }
            return IPhoneSetupGuide(phoneName: real?.name, macName: macName, overall: overall, steps: steps, otherDriver: other)
        }
        if macBluetoothOn == false { return guide(real == nil ? .noPhone : .settingUp, current: .bluetoothOn) }
        switch readiness {
        case .ready?:
            // Ready means the Mac's pointer reaches the phone; AssistiveTouch is the phone's own switch, which
            // cmux can't read: it stays the last step to check while trying it.
            return guide(.ready, current: .assistiveTouch)
        case .needsSetup(let step)?:
            let id = stepID(step)
            return guide(real == nil ? .noPhone : .settingUp, current: id)
        case .unavailable(let why)?:
            if why == BluetoothStrings.helperOff { return guide(real == nil ? .noPhone : .settingUp, current: .allowBluetooth) }
            // The driver's "can't act as a keyboard" is what an off Bluetooth looks like when the Mac's state is unknown.
            if why == BluetoothStrings.unavailable, macBluetoothOn == nil { return guide(.settingUp, current: .bluetoothOn) }
            return guide(.unavailable(why), current: .bluetoothOn)
        case nil:
            // Not read yet: the first step that can't be known done.
            return guide(real == nil ? .noPhone : .settingUp, current: macBluetoothOn == true ? .allowBluetooth : .bluetoothOn)
        }
    }

    /// The checklist step a Bluetooth readiness sentence stands for.
    static func stepID(_ step: String) -> StepID {
        switch step {
        case BluetoothStrings.permission: .allowBluetooth
        case BluetoothStrings.connectCable: .cableAndTrust
        case BluetoothStrings.pair: .pair
        default: .bluetoothOn
        }
    }

    static func action(_ id: StepID, _ readiness: IPhoneDriverReadiness?) -> MacStep? {
        switch id {
        case .bluetoothOn: .openBluetooth
        case .allowBluetooth: readiness == .unavailable(BluetoothStrings.helperOff) ? .setUpComputerUse : .allowBluetooth
        case .cableAndTrust: nil
        case .pair: .startPairing
        case .assistiveTouch: readiness == .ready ? .tryIt : nil
        }
    }

    /// A failed step as one short sentence for the person (``PhoneErrorCopy``); the detail goes to the log.
    public static func sentence(for error: any Error) -> String { PhoneErrorCopy.forPerson(error) }

    /// Whether the phone tab offers the guide for `phone`: a real iPhone none of whose drivers is ready (read at
    /// least once, so a phone still being checked shows nothing).
    public static func offers(phone: PhoneDevice?, readiness: [IPhoneDriverKind: IPhoneDriverReadiness]) -> Bool {
        phone?.mode == .device && !readiness.isEmpty && !readiness.values.contains(.ready)
    }

    /// ``readMacBluetoothOn(file:)`` on `work`'s files lane, off the main actor and the cooperative pool.
    public static func macBluetoothOn(on work: BackgroundWork) async -> Bool? {
        (try? await work.run(.userVisible, mayBlock: .files) { readMacBluetoothOn() }) ?? nil
    }

    /// Whether this Mac's Bluetooth is on, read from the system's Bluetooth preferences without asking for any
    /// permission; nil when it can't be read. Blocking (reads a file): ``macBluetoothOn(on:)`` runs it on a files lane.
    public static func readMacBluetoothOn(file: URL = URL(fileURLWithPath: "/Library/Preferences/com.apple.Bluetooth.plist")) -> Bool? {
        guard let data = try? Data(blockingContentsOf: file),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let state = plist["ControllerPowerState"] as? Int else { return nil }
        return state != 0
    }
}
