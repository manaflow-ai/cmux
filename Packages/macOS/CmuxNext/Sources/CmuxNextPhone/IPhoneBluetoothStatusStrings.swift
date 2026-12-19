import Foundation

/// iPhone Use's Bluetooth status line (Localizable.xcstrings in this module): one short line each.
public struct IPhoneBluetoothStatusStrings {
    public init() {}
    public static func line(_ next: IPhoneBluetoothStatus.Next?, macName: String) -> String {
        guard let next else { return ready }
        switch next {
        case .connectPhone: return t("phone.status.connectPhone", "Plug in your iPhone with a cable.")
        case .trust: return t("phone.status.trust", "Plug in your iPhone, unlock it and tap Trust.")
        case .macBluetoothOff: return t("phone.status.macBluetoothOff", "Turn on Bluetooth on this Mac.")
        case .allowBluetooth: return t("phone.status.allowBluetooth", "Allow cmux to use Bluetooth.")
        case .allowingBluetooth: return t("phone.status.allowingBluetooth", "Checking Bluetooth permission…")
        case .pair:
            return String(format: t("phone.status.pair", "On your iPhone, open Settings > Bluetooth and tap “%@”, then Pair."), macName)
        case .developerMode:
            return t("phone.status.developerMode", "On your iPhone, turn on Settings > Privacy & Security > Developer Mode, then restart it.")
        case .unavailable(let why): return why
        case .checking: return t("phone.status.checking", "Checking…")
        }
    }

    public static var ready: String {
        t("phone.status.readyTry", "Ready. Ask an agent to use your iPhone, for example “take a screenshot of my iPhone”.")
    }

    /// Each checklist step's short title.
    public static func title(_ step: IPhoneBluetoothStatus.Step) -> String {
        switch step {
        case .trust: return t("phone.step.trust.title", "Connect and trust")
        case .macBluetooth: return t("phone.step.macBluetooth.title", "Turn on Bluetooth")
        case .allowBluetooth: return t("phone.step.allowBluetooth.title", "Allow Bluetooth")
        case .pair: return t("phone.step.pair.title", "Pair your iPhone")
        case .developerMode: return t("phone.step.developerMode.title", "Turn on Developer Mode")
        case .assistiveTouch: return t("phone.step.assistiveTouch.title", "Show the pointer")
        }
    }

    /// Each checklist step's one how-to line.
    public static func detail(_ step: IPhoneBluetoothStatus.Step, macName: String) -> String {
        switch step {
        case .trust:
            // The cable stays in: screenshots, the Bluetooth address and opening apps go over it; Bluetooth carries only
            // the input (a user's agent had to explain this, 2026-12-18).
            return t("phone.step.trust.keepPlugged.detail",
                     "Plug your iPhone into this Mac with a cable, unlock it and tap Trust. Keep it plugged in: agents see its screen over the cable, and Bluetooth carries their taps and typing.")
        case .macBluetooth: return t("phone.step.macBluetooth.detail", "On this Mac: System Settings > Bluetooth.")
        case .allowBluetooth:
            return t("phone.step.allowBluetooth.detail", "cmux becomes your iPhone’s keyboard and pointer. macOS asks once.")
        case .pair:
            return String(format: t("phone.step.pair.detail", "On your iPhone: Settings > Bluetooth, tap “%@”, then Pair."), macName)
        case .developerMode:
            return t("phone.step.developerMode.detail",
                     "On your iPhone: Settings > Privacy & Security > Developer Mode, then restart. Screenshots and opening apps need it.")
        case .assistiveTouch:
            return t("phone.step.assistiveTouch.detail",
                     "On your iPhone: Settings > Accessibility > Touch > AssistiveTouch. cmux can’t check this one.")
        }
    }

    /// The phone tab's link to the whole checklist in Settings > iPhone Use.
    public static var showSteps: String { t("phone.status.showSteps", "All Steps…") }
    public static var allowBluetooth: String { t("phone.status.allowBluetoothButton", "Allow Bluetooth") }
    public static var dismiss: String { t("phone.setup.dismiss", "Dismiss") }

    private static func t(_ key: StaticString, _ english: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: english, bundle: .localizedModule)
    }
}
