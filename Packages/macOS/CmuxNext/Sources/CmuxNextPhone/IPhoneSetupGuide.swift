public import CmuxNextWakeups
import CmuxNextCompat
public import Foundation

/// Set Up iPhone (`phone.setupGuide`): the Bluetooth onboarding for one real iPhone (Bluetooth is iPhone Use's way,
/// the owner 2026-12-11; xctest and mirroring stay for development and are not shown). One checklist in the order
/// the person does it, each step with what to do and what to expect, then Try It:
///
/// 1. Plug in the iPhone, unlock it, tap Trust (read from the phone over the cable, apart from Bluetooth).
/// 2. Allow cmux to use Bluetooth (one macOS prompt, asked by the Mac's Bluetooth helper).
/// 3. Pair: one Pair tap on the iPhone the first time; done once the Mac's keyboard and pointer reach the phone.
/// 4. AssistiveTouch: cmux can't read that switch, so the person tests the pointer and says whether they saw it.
///
/// Each step is done by its own fact, so a step already done (an iPhone paired earlier) shows checked; the first
/// step not done is the one current step with its buttons; the rest wait, dimmed. The view only draws this.
public struct IPhoneSetupGuide: Sendable, Hashable {
    public enum StepID: String, Sendable, Hashable, CaseIterable {
        case cableAndTrust, allowBluetooth, pair, assistiveTouch
    }

    public struct Step: Sendable, Hashable {
        public enum State: Sendable, Hashable { case done, current, todo }
        public let id: StepID
        public let state: State
        /// The buttons of the current step, the first one primary.
        public let actions: [MacStep]
        /// A line about where the step stands now (waiting for the phone, Bluetooth off), under its detail.
        public let note: Note?

        public init(id: StepID, state: State, actions: [MacStep] = [], note: Note? = nil) {
            self.id = id
            self.state = state
            self.actions = actions
            self.note = note
        }
    }

    public enum Note: Sendable, Hashable {
        /// Bluetooth is off on this Mac: the step can't go on until it is on.
        case macBluetoothOff
        /// Start Pairing was clicked: the Mac waits for the Pair tap on the phone.
        case waitingForPair
        /// The pointer test ran: did the person see the pointer?
        case askPointer
        /// The person saw no pointer.
        case noPointer
    }

    /// A button the guide offers.
    public enum MacStep: String, Sendable, Hashable {
        /// Opens System Settings > Bluetooth.
        case openBluetooth
        /// Asks for Bluetooth through the Mac's Bluetooth helper (macOS asks once, never a second prompt).
        case allowBluetooth
        /// The same button while the helper isn't running: starts it, which asks for the permission.
        case startBluetoothHelper
        /// Makes this Mac connectable as a keyboard and pointer and waits for the phone's Pair tap.
        case startPairing
        /// Presses the iPhone's pointer once at the top of the screen, so a person with AssistiveTouch on sees it.
        case testPointer
        case pointerSeen
        case pointerNotSeen
        /// Opens the phone's tab.
        case tryIt
    }

    public enum Overall: Sendable, Hashable {
        /// The first look for phones hasn't finished.
        case looking
        /// No real iPhone is connected.
        case noPhone
        case settingUp
        /// Every step done: Try It.
        case ready
        /// This Mac can't drive an iPhone over Bluetooth (why, one sentence).
        case unavailable(String)
    }

    /// What the guide knows, read by the window on each check.
    public struct Facts: Sendable, Hashable {
        public var phone: PhoneDevice?
        /// Whether the first look for phones finished.
        public var looked = true
        /// Whether the phone answers over the cable (wired, unlocked once, Trust tapped); nil before it is read.
        public var trusted: Bool?
        /// The Bluetooth driver's readiness for the phone; nil before it is read.
        public var readiness: IPhoneDriverReadiness?
        /// Whether this Mac's Bluetooth is on; nil when unknown.
        public var macBluetoothOn: Bool?
        /// Start Pairing was clicked and the phone hasn't connected yet.
        public var pairing = false
        public var pointer: PointerCheck = .untested
        public var setting: IPhoneDriverSetting = .default
        /// This Mac's name, as the iPhone lists it under Bluetooth > Other Devices.
        public var macName = "Mac"

        public init(phone: PhoneDevice?, looked: Bool = true, trusted: Bool? = nil, readiness: IPhoneDriverReadiness? = nil,
                    macBluetoothOn: Bool? = nil, pairing: Bool = false, pointer: PointerCheck = .untested,
                    setting: IPhoneDriverSetting = .default, macName: String = "Mac") {
            self.phone = phone
            self.looked = looked
            self.trusted = trusted
            self.readiness = readiness
            self.macBluetoothOn = macBluetoothOn
            self.pairing = pairing
            self.pointer = pointer
            self.setting = setting
            self.macName = macName
        }
    }

    /// The AssistiveTouch check: cmux can't read the switch, so the person says whether the test pointer showed.
    public enum PointerCheck: Sendable, Hashable { case untested, asking, seen, notSeen }

    /// The real iPhone the guide is for; nil when none is connected.
    public let phoneName: String?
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

    public var current: Step? { steps.first { $0.state == .current } }

    /// For agents (tool errors, `phone.status`): where the person sets the phone up. Not localized: agents read it.
    public static let agentPointer =
        "The person can set it up in cmux with Set Up iPhone (the phone tab's link, Settings > iPhone Use, or `cmux phone setup`); the steps on the phone are theirs."

    /// The guide from what the window read.
    public static func make(_ facts: Facts) -> IPhoneSetupGuide {
        let real = facts.phone?.mode == .device ? facts.phone : nil
        let other = facts.setting.pinned.flatMap { $0 == .bluetooth ? nil : $0 }
        let readiness = facts.readiness
        let bluetoothStep = readiness.flatMap { readiness -> StepID? in
            switch readiness {
            case .ready: nil
            case .needsSetup(let sentence): stepID(sentence)
            case .unavailable(BluetoothStrings.helperOff): .allowBluetooth
            case .unavailable: nil
            }
        }
        let ready = readiness == .ready
        let done: [StepID: Bool] = [
            // The cable step is the phone's own answer over the cable; a paired, working phone has it too.
            .cableAndTrust: real != nil && (facts.trusted == true || ready || bluetoothStep == .pair),
            .allowBluetooth: readiness != nil && bluetoothStep != .allowBluetooth
                && readiness != .unavailable(BluetoothStrings.unavailable),
            .pair: ready,
            .assistiveTouch: ready && facts.pointer == .seen,
        ]
        let overall: Overall
        if !facts.looked {
            overall = .looking
        } else if real == nil {
            overall = .noPhone
        } else if case .unavailable(let why)? = readiness, why != BluetoothStrings.helperOff, facts.macBluetoothOn != false {
            overall = .unavailable(why)
        } else if StepID.allCases.allSatisfy({ done[$0] == true }) {
            overall = .ready
        } else {
            overall = .settingUp
        }
        let currentID: StepID? = switch overall {
        case .looking, .noPhone: .cableAndTrust
        case .unavailable, .ready: nil
        case .settingUp: StepID.allCases.first { done[$0] != true }
        }
        let steps = StepID.allCases.map { id -> Step in
            if id == currentID { return currentStep(id, facts, real: real) }
            return Step(id: id, state: done[id] == true && real != nil ? .done : .todo)
        }
        return IPhoneSetupGuide(phoneName: real?.name, macName: facts.macName, overall: overall, steps: steps, otherDriver: other)
    }

    /// The current step's buttons and note.
    static func currentStep(_ id: StepID, _ facts: Facts, real: PhoneDevice?) -> Step {
        let bluetoothOff = facts.macBluetoothOn == false
        switch id {
        case .cableAndTrust:
            return Step(id: id, state: .current)
        case .allowBluetooth:
            if bluetoothOff { return Step(id: id, state: .current, actions: [.openBluetooth], note: .macBluetoothOff) }
            let helperOff = facts.readiness == .unavailable(BluetoothStrings.helperOff)
            return Step(id: id, state: .current, actions: [helperOff ? .startBluetoothHelper : .allowBluetooth])
        case .pair:
            if bluetoothOff { return Step(id: id, state: .current, actions: [.openBluetooth], note: .macBluetoothOff) }
            return Step(id: id, state: .current, actions: facts.pairing ? [] : [.startPairing],
                        note: facts.pairing ? .waitingForPair : nil)
        case .assistiveTouch:
            switch facts.pointer {
            case .asking: return Step(id: id, state: .current, actions: [.pointerSeen, .pointerNotSeen], note: .askPointer)
            case .notSeen: return Step(id: id, state: .current, actions: [.testPointer], note: .noPointer)
            case .untested, .seen: return Step(id: id, state: .current, actions: [.testPointer])
            }
        }
    }

    /// The checklist step a Bluetooth readiness sentence stands for (nil: not a step of this list).
    static func stepID(_ step: String) -> StepID? {
        switch step {
        case BluetoothStrings.permission: .allowBluetooth
        case BluetoothStrings.connectCable: .cableAndTrust
        case BluetoothStrings.pair: .pair
        default: nil
        }
    }

    /// Where the pointer test presses: the status bar's right side, clear of the Dynamic Island, where a press opens
    /// nothing (at most it scrolls the app on screen to the top).
    public static let pointerTestPoint = PhonePoint(x: 300, y: 8)

    /// Whether `udid` answers over the cable (wired and trusted), read on `work`'s system lane (up to 3 s).
    public static func cableTrusted(_ udid: String, on work: BackgroundWork) async -> Bool {
        (try? await work.run(.userVisible, mayBlock: .system) { LockdownValues.read(udid: udid) != nil }) ?? false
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
