import Foundation

/// iPhone Use's Bluetooth status line (Localizable.xcstrings in this module): one short line each.
public struct IPhoneBluetoothStatusStrings {
    public static func line(_ next: IPhoneBluetoothStatus.Next?, macName: String) -> String {
        guard let next else { return ready }
        switch next {
        case .connectPhone: return t("phone.status.connectPhone", "Plug in your iPhone with a cable.")
        case .trust: return t("phone.status.trust", "Plug in your iPhone, unlock it and tap Trust.")
        case .macBluetoothOff: return t("phone.status.macBluetoothOff", "Turn on Bluetooth on this Mac.")
        case .allowBluetooth: return t("phone.status.allowBluetooth", "Allow cmux to use Bluetooth.")
        case .pair:
            return String(format: t("phone.status.pair", "On your iPhone, open Settings > Bluetooth and tap “%@”, then Pair."), macName)
        case .developerMode:
            return t("phone.status.developerMode", "On your iPhone, turn on Settings > Privacy & Security > Developer Mode, then restart it.")
        case .unavailable(let why): return why
        case .checking: return t("phone.status.checking", "Checking…")
        }
    }

    public static var ready: String {
        t("phone.status.ready", "Ready. If no pointer shows, turn on AssistiveTouch: Settings > Accessibility > Touch.")
    }
    public static var allowBluetooth: String { t("phone.status.allowBluetoothButton", "Allow Bluetooth") }
    public static var dismiss: String { t("phone.setup.dismiss", "Dismiss") }

    private static func t(_ key: StaticString, _ english: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: english, bundle: .localizedModule)
    }
}
