import Foundation

/// Strings of extension install and permission prompts and of the omnibox
/// keyword chip: Chrome 156's text (`generated_resources.grd`, `IDS_EXTENSION_*PROMPT*`).
extension Strings {
    static func extensionAddTitle(_ name: String) -> String {
        String(localized: "browser.extensionPrompt.addTitle", defaultValue: "Add \"\(name)\"?", bundle: .localizedModule)
    }
    static func extensionPermissionsTitle(_ name: String) -> String {
        String(localized: "browser.extensionPrompt.permissionsTitle", defaultValue: "\"\(name)\" has requested additional permissions.", bundle: .localizedModule)
    }
    static func extensionReEnableTitle(_ name: String) -> String {
        String(localized: "browser.extensionPrompt.reEnableTitle", defaultValue: "The newest version of \"\(name)\" has been disabled because it requires more permissions.", bundle: .localizedModule)
    }
    static func extensionRepairTitle(_ name: String) -> String {
        String(localized: "browser.extensionPrompt.repairTitle", defaultValue: "Repair \"\(name)\"?", bundle: .localizedModule)
    }
    static var extensionCanHeading: String {
        String(localized: "browser.extensionPrompt.canHeading", defaultValue: "It can:", bundle: .localizedModule)
    }
    /// Chrome's `IDS_EXTENSION_PROMPT_WANTS_ACCESS_TO`: the permissions prompt's heading.
    static var extensionCouldHeading: String {
        String(localized: "browser.extensionPrompt.couldHeading", defaultValue: "It could:", bundle: .localizedModule)
    }
    /// Chrome's `IDS_EXTENSION_PROMPT_WILL_NOW_HAVE_ACCESS_TO`: the re-enable prompt's heading.
    static var extensionCanNowHeading: String {
        String(localized: "browser.extensionPrompt.canNowHeading", defaultValue: "It can now:", bundle: .localizedModule)
    }
    static var extensionNoPermissions: String {
        String(localized: "browser.extensionPrompt.noPermissions", defaultValue: "It needs no special access.", bundle: .localizedModule)
    }
    static var extensionAdd: String {
        String(localized: "browser.extensionPrompt.add", defaultValue: "Add extension", bundle: .localizedModule)
    }
    static var extensionAllow: String {
        String(localized: "browser.extensionPrompt.allow", defaultValue: "Allow", bundle: .localizedModule)
    }
    static var extensionTurnOn: String {
        String(localized: "browser.extensionPrompt.turnOn", defaultValue: "Re-enable", bundle: .localizedModule)
    }
    static var extensionRepair: String {
        String(localized: "browser.extensionPrompt.repair", defaultValue: "Repair", bundle: .localizedModule)
    }
    static var extensionDeny: String {
        String(localized: "browser.extensionPrompt.deny", defaultValue: "Deny", bundle: .localizedModule)
    }
    static var extensionCancel: String {
        String(localized: "browser.extensionPrompt.cancel", defaultValue: "Cancel", bundle: .localizedModule)
    }
    static func extensionAdded(_ name: String) -> String {
        String(localized: "browser.extensionPrompt.added",
               defaultValue: "“\(name)” was added. Pin it from the Extensions menu.", bundle: .localizedModule)
    }
}
