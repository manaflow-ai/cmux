public import CmuxNextWakeups
import CmuxNextCompat
public import Foundation

/// iPhone Use's one-line Bluetooth status for a real iPhone (Bluetooth is iPhone Use's only public way, the owner
/// 2026-12-11): the connected iPhone's name, and either Ready or the single next step. No wizard, no window: the
/// same line shows in Settings > iPhone Use, in the phone tab and in agents' refusals.
///
/// The next step, in the order the person does them: plug in and Trust (read over the cable, apart from Bluetooth,
/// so the phone shows by name even when Bluetooth can't be used yet), Bluetooth on (this Mac), allow cmux to use
/// Bluetooth (one macOS prompt, through the Mac's Bluetooth helper), one Pair tap on the iPhone, then Developer Mode on
/// the iPhone (screenshots and app launches over the cable need it). AssistiveTouch can't be read, so Ready says it is
/// needed.
public struct IPhoneBluetoothStatus: Sendable, Hashable {
    public enum Next: Sendable, Hashable {
        /// No real iPhone is connected.
        case connectPhone
        /// Plugged in but it doesn't answer over the cable: unlock it and tap Trust.
        case trust
        /// Bluetooth is off on this Mac.
        case macBluetoothOff
        /// cmux may not use Bluetooth yet (the one permission, with a button).
        case allowBluetooth
        /// Allow Bluetooth was clicked and its answer is being read (the macOS prompt, then a fresh status read, a
        /// few seconds): the line says so and shows progress instead of the button (owner 2026-12-15: three silent
        /// seconds before the checkmark).
        case allowingBluetooth
        /// One Pair tap on the iPhone.
        case pair
        /// Developer Mode is off on the iPhone: screenshots and app launches over the cable need it.
        case developerMode
        /// This Mac can't act as a Bluetooth keyboard and pointer (why, one sentence).
        case unavailable(String)
        /// The first check hasn't finished.
        case checking
    }

    /// The real iPhone the status is about; nil when none is connected.
    public let phone: PhoneDeviceID?
    public let phoneName: String?
    /// The next step, nil when ready.
    public let next: Next?
    /// This Mac's name, as the iPhone lists it under Bluetooth > Other Devices.
    public let macName: String

    public init(phone: PhoneDeviceID?, phoneName: String?, next: Next?, macName: String) {
        self.phone = phone
        self.phoneName = phoneName
        self.next = next
        self.macName = macName
    }

    public var isReady: Bool { next == nil }

    /// The one line for the person (localized).
    public var line: String { IPhoneBluetoothStatusStrings.line(next, macName: macName) }

    /// The button the line offers: only Allow Bluetooth, which runs `phone.allowBluetooth`.
    public var offersAllowBluetooth: Bool { next == .allowBluetooth }

    /// Whether cmux is working on the step right now (the line shows progress, no button).
    public var isBusy: Bool { next == .allowingBluetooth }

    /// The same status while Allow Bluetooth's answer is read; unchanged when Allow Bluetooth isn't the step.
    public var allowing: IPhoneBluetoothStatus {
        guard next == .allowBluetooth else { return self }
        return IPhoneBluetoothStatus(phone: phone, phoneName: phoneName, next: .allowingBluetooth, macName: macName)
    }

    /// What the status is read from.
    public struct Facts: Sendable, Hashable {
        public var phone: PhoneDevice?
        /// Whether the phone answers over the cable (wired, Trust tapped); nil before it is read.
        public var trusted: Bool?
        /// Whether Developer Mode is on, read over the cable with ``trusted``; nil when unknown.
        public var developerMode: Bool?
        /// The Bluetooth driver's readiness for the phone; nil before it is read.
        public var readiness: IPhoneDriverReadiness?
        /// Whether this Mac's Bluetooth is on; nil when unknown.
        public var macBluetoothOn: Bool?
        public var macName: String

        public init(phone: PhoneDevice?, trusted: Bool? = nil, readiness: IPhoneDriverReadiness? = nil, macBluetoothOn: Bool? = nil,
                    developerMode: Bool? = nil, macName: String = "Mac") {
            self.phone = phone
            self.trusted = trusted
            self.developerMode = developerMode
            self.readiness = readiness
            self.macBluetoothOn = macBluetoothOn
            self.macName = macName
        }
    }

    public static func make(_ facts: Facts) -> IPhoneBluetoothStatus {
        let real = facts.phone?.mode == .device ? facts.phone : nil
        func status(_ next: Next?) -> IPhoneBluetoothStatus {
            IPhoneBluetoothStatus(phone: real?.id, phoneName: real?.name, next: next, macName: facts.macName)
        }
        guard real != nil else { return status(.connectPhone) }
        switch facts.readiness {
        case .ready?: return status(facts.developerMode == false ? .developerMode : nil)
        case .needsSetup(BluetoothStrings.connectCable)?: return status(.trust)
        case nil where facts.trusted == nil: return status(.checking)
        default: break
        }
        if facts.trusted == false { return status(.trust) }
        if facts.macBluetoothOn == false || facts.readiness == .unavailable(BluetoothStrings.macBluetoothOff) {
            return status(.macBluetoothOff)
        }
        switch facts.readiness {
        case .needsSetup(BluetoothStrings.permission)?, .unavailable(BluetoothStrings.helperOff)?: return status(.allowBluetooth)
        case .needsSetup(BluetoothStrings.pair)?: return status(.pair)
        case .needsSetup(let step)?: return status(.unavailable(step))
        case .unavailable(let why)?: return status(.unavailable(why))
        case .ready?, nil: return status(.checking)
        }
    }

    /// For agents (tool errors, `phone.status`): where the person sees the same step. Not localized: agents read it.
    public static let agentPointer = "The person sees the same step in Settings > iPhone Use."

    /// Whether `udid` answers over the cable (wired and trusted) and, when it does, whether Developer Mode is on; read on
    /// `work`'s system lane (up to 3 s).
    public static func cable(_ udid: String, on work: BackgroundWork) async -> (trusted: Bool, developerMode: Bool?) {
        let values = try? await work.run(.userVisible, mayBlock: .system) { LockdownValues.read(udid: udid) }
        guard let values = values ?? nil else { return (false, nil) }
        return (true, values.developerMode)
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

/// How ``PhoneService`` reads the Bluetooth status: the app's blocking-work lanes and this Mac's name.
public struct IPhoneBluetoothStatusReader: Sendable {
    /// A status read this recently is reused (the phone tab and Settings both ask on every redraw).
    static let fresh: Duration = .seconds(5)
    public let work: BackgroundWork
    public let macName: @Sendable () async -> String

    public init(work: BackgroundWork, macName: @escaping @Sendable () async -> String) {
        self.work = work
        self.macName = macName
    }
}
