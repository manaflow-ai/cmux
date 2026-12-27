import AppKit
import CmuxNextAgentPane
import CmuxNextDesign
import CmuxNextSettings

/// The native card for a command's person-only change (SECURITY): `cmux settings set <user-only key> <value>
/// --confirm`, Set Workspace Localhost. It names the change and takes only the person's own click on its
/// button, or Touch ID (``CmuxPersonConfirmation``), so an agent in a terminal cannot answer it, nor can
/// a Return the person types for something else. No window to attach to means no, as a declined card.
@MainActor
enum UserOnlySettingConfirmation {
    static func install(_ settings: SettingsController, services: AppServices) {
        settings.userOnlyConfirmation = { [weak services] key, value in
            await ask(spec(key: key, value: value), reason: SettingsSchema.protectedChangeReason([key]), services)
        }
        settings.personGate.ask = { [weak services] in await owner($0, services) }
    }

    /// What the `--confirm` card shows.
    static func spec(key: String, value: JSONValue?) -> CmuxDialogSpec { spec(ConfirmationStrings.userOnlySettingTitle(key), body(key: key, value: value)) }

    static func spec(_ title: String, _ body: String) -> CmuxDialogSpec {
        CmuxPersonConfirmation.spec(title: title, body: body, confirm: ConfirmationStrings.userOnlySettingButton, cancel: ConfirmationStrings.cancel,
                                    otherWay: SettingsSchema.protectedChangeOwnerButton)
    }

    /// Shows the card on the active window; `reason` is its Touch ID or password question.
    static func ask(_ spec: CmuxDialogSpec, reason: String, _ services: AppServices?) async -> Bool {
        guard let services, let window = services.windows.active?.window else { return false }
        return await services.personInput.confirmation.ask(spec, over: window) { [weak services] in await owner(reason, services) }
    }

    /// SECURITY: Touch ID or the login password, one question at a time.
    private static func owner(_ reason: String, _ services: AppServices?) async -> Bool {
        await services?.wideningGate.confirmOnce { await LocalDeviceOwnerAuthenticator().authenticate(reason: reason) } ?? false
    }

    /// The sheet's text: the key and the value it sets (a reset shows the schema default it returns
    /// to). Turning hang reports on also shows the card's privacy summary, because the approval
    /// records this Mac's consent (``HangReportsController/recordUserWrite(defaults:path:value:)``).
    static func body(key: String, value: JSONValue?) -> String {
        let shown = value ?? SettingsSchema.descriptor(for: CmuxConfigFile.keyPath(from: key))?.defaultValue ?? .null
        let text = ConfirmationStrings.userOnlySettingBody(key, shown.compactText)
        guard CmuxConfigFile.keyPath(from: key) == HangReportsSetting.configPath, shown == .bool(true) else { return text }
        return text + "\n\n" + HangReportsStrings.privacySummary
    }
}
