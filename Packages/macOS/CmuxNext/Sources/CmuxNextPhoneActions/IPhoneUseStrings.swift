import Foundation

/// iPhone Use's words in the app: the approval card and action refusals (Resources/IPhoneUse.xcstrings).
enum IPhoneUseStrings {
    static var agentsCannotApprove: String {
        t("handlers.iphoneUse.agentsCannotApprove", "Only the person can answer iPhone Use requests or change saved approvals.")
    }
    static var noSuchRequest: String {
        t("handlers.iphoneUse.noSuchRequest", "No iPhone Use request with that id is waiting (answered or expired).")
    }
    static var allowCameraPersonOnly: String {
        t("handlers.iphoneUse.allowCameraPersonOnly", "Only the person can allow Camera, from Settings > iPhone Use.")
    }
    static var anAgent: String { t("iphoneUse.approval.anAgent", "An agent") }

    /// "Claude Code wants to use Aziz’s iPhone".
    static func title(agent: String, phone: String) -> String {
        String(format: t("iphoneUse.approval.title", "%1$@ wants to use %2$@"), agent, phone)
    }
    static var body: String { t("iphoneUse.approval.body", "It can see the screen, tap, type and open apps on this phone.") }
    static var allowOnce: String { t("iphoneUse.approval.allowOnce", "Allow Once") }
    static var allowSession: String { t("iphoneUse.approval.allowSession", "Allow for This Session") }
    static var always: String { t("iphoneUse.approval.always", "Always Allow This Phone") }
    static var deny: String { t("iphoneUse.approval.deny", "Deny") }
    static var never: String { t("iphoneUse.approval.never", "Never") }

    private static func t(_ key: StaticString, _ english: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: english, table: "IPhoneUse", bundle: .localizedModule)
    }
}
