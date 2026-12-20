import Foundation

/// iPhone Use's two connections in the person's words (Localizable.xcstrings in this module): each option's title and
/// what it needs, Cable's checklist, and the one line saying which connection a phone uses and why.
public struct IPhoneConnectionStrings {
    public init() {}
    public static func title(_ connection: IPhoneConnectionKind) -> String {
        switch connection {
        case .cable: t("phone.connection.cable.title", "Cable")
        case .bluetooth: t("phone.connection.bluetooth.title", "Bluetooth")
        }
    }

    /// What the option gives and what it needs, one or two short sentences.
    public static func needs(_ connection: IPhoneConnectionKind) -> String {
        switch connection {
        case .cable:
            t("phone.connection.cable.needs",
              "Live screen, real touches, buttons and keys over the USB cable, with no AssistiveTouch. Needs Xcode on this Mac, Developer Mode on the iPhone and the cable plugged in.")
        case .bluetooth:
            t("phone.connection.bluetooth.needs",
              "This Mac acts as a Bluetooth keyboard and pointer. Needs pairing and AssistiveTouch; the screen still comes over the cable.")
        }
    }

    /// A Cable step's title. Trust and Developer Mode are the Bluetooth checklist's own steps, in the same words.
    public static func title(_ step: IPhoneCableStep) -> String {
        switch step {
        case .xcode: t("phone.step.xcode.title", "Install Xcode and open it once")
        case .trust: IPhoneBluetoothStatusStrings.title(.trust)
        case .developerMode: IPhoneBluetoothStatusStrings.title(.developerMode)
        case .developerTools: t("phone.step.developerTools.title", "Developer tools ready on the iPhone")
        }
    }

    /// A Cable step's one how-to line.
    public static func detail(_ step: IPhoneCableStep) -> String {
        switch step {
        case .xcode:
            t("phone.step.xcode.detail", "On this Mac: install Xcode from the App Store, open it once and let it finish installing.")
        case .trust: IPhoneBluetoothStatusStrings.detail(.trust, macName: "")
        case .developerMode: IPhoneBluetoothStatusStrings.detail(.developerMode, macName: "")
        case .developerTools:
            t("phone.step.developerTools.detail",
              "Keep your iPhone unlocked and plugged in, then open Xcode > Window > Devices and Simulators and wait until it finishes preparing the iPhone.")
        }
    }

    /// Which connection the phone uses and why, one line.
    public static func reason(_ status: IPhoneConnectionStatus) -> String {
        switch (status.connection, status.reason) {
        case (.cable, .cableReady): return t("phone.connection.reason.cableReady", "Using Cable: every step is done.")
        case (_, .cableStep):
            switch status.step {
            case .xcode?: return t("phone.connection.reason.xcode", "Using Bluetooth: Xcode isn’t set up for Cable yet.")
            case .trust?: return t("phone.connection.reason.trust", "Using Bluetooth: plug in your iPhone and tap Trust to use Cable.")
            case .developerMode?: return t("phone.connection.reason.developerMode", "Using Bluetooth: Developer Mode is off.")
            case .developerTools?, nil:
                return t("phone.connection.reason.developerTools", "Using Bluetooth: the iPhone’s developer tools aren’t ready yet.")
            }
        case (_, .cableChecking): return t("phone.connection.reason.checking", "Using Bluetooth while cmux checks Cable.")
        case (.bluetooth, .cableNotAvailable):
            return t("phone.connection.reason.notAvailable", "Using Bluetooth: this version of cmux can’t use Cable yet.")
        case (.cable, .cableNotAvailable):
            return t("phone.connection.reason.cableChosenNotAvailable", "Cable is chosen in Settings, but this version of cmux can’t use it yet.")
        case (.bluetooth, .chosen), (.bluetooth, .cableReady):
            return t("phone.connection.reason.chosenBluetooth", "Using Bluetooth, as chosen in Settings.")
        case (.cable, .chosen):
            return status.cableReady
                ? t("phone.connection.reason.chosenCable", "Using Cable, as chosen in Settings.")
                : t("phone.connection.reason.cableNotReady", "Cable is chosen in Settings, but one of its steps is left.")
        }
    }

    private static func t(_ key: StaticString, _ english: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: english, bundle: .localizedModule)
    }
}
