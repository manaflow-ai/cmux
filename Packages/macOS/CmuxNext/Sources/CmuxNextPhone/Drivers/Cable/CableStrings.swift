import Foundation

/// The Cable driver's setup sentences (Localizable.xcstrings in this module). Trust is the Bluetooth driver's own
/// sentence (``BluetoothStrings/connectCable``): the same step.
enum CableStrings {
    static var xcode: String {
        t("phone.cable.xcode", "Install Xcode on this Mac and open it once.")
    }
    static var connect: String {
        t("phone.cable.connect", "Unlock your iPhone and plug it into this Mac.")
    }
    static var helperMissing: String {
        t("phone.cable.helperMissing", "This build of cmux can't use Cable. Use Bluetooth instead.")
    }
    static var incompatible: String {
        t("phone.cable.incompatible", "Cable doesn't work with this version of Xcode yet. Update cmux, or use Bluetooth.")
    }
    static var failed: String {
        t("phone.cable.failed", "Cable isn't working right now. Use Bluetooth instead.")
    }

    private static func t(_ key: StaticString, _ english: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: english, bundle: .localizedModule)
    }
}
