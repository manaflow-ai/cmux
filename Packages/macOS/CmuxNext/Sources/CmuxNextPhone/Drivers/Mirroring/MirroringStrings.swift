import Foundation

/// The mirroring driver's setup steps, one short sentence each (Localizable.xcstrings in this module).
struct MirroringStrings {
    static var open: String {
        t("phone.mirroring.open", "Open iPhone Mirroring on this Mac and connect this iPhone.")
    }
    static var connect: String {
        t("phone.mirroring.connect", "Unlock this iPhone and connect it in iPhone Mirroring.")
    }
    /// The phone is unlocked and in use, so iPhone Mirroring paused (the phone tab's error and the driver's step).
    static var lockPhone: String {
        t("phone.mirroring.lockPhone", "Lock the iPhone to mirror it.")
    }
    static var otherPhone: String {
        t("phone.mirroring.otherPhone", "iPhone Mirroring is set up with another iPhone. Choose this one in System Settings > Desktop & Dock.")
    }
    static var permission: String {
        t("phone.mirroring.permission", "Allow cmux Remote Screen Recording and Accessibility in System Settings > Privacy & Security.")
    }
    static var helperOff: String {
        t("phone.mirroring.helperOff", "Turn on Computer Use in cmux to drive iPhone Mirroring.")
    }

    private static func t(_ key: StaticString, _ english: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: english, bundle: .localizedModule)
    }
}
