import AppKit
import CmuxNextAgentPane
import CmuxNextDesign
import CmuxNextSettings

/// The native card for `cmux settings set <user-only key> <value> --confirm` (SECURITY,
/// agent_settable): it names the key and the value and takes only the person's own click on its
/// button, or Touch ID (``CmuxPersonConfirmation``), so an agent in a terminal cannot answer it, nor can
/// a Return the person types for something else. No window to attach to means no, as a declined card.
@MainActor
enum UserOnlySettingConfirmation {
    static func install(_ settings: SettingsController, services: AppServices) {
        let card = CmuxPersonConfirmation(isPersonEvent: { [weak services] in services?.personInput.isPerson($0) ?? false })
        settings.userOnlyConfirmation = { [weak services] key, value in
            guard let window = services?.windows.active?.window else { return false }
            return await card.ask(spec(key: key, value: value), over: window) { [weak services] in await owner(SettingsSchema.protectedChangeReason([key]), services) }
        }
        settings.personGate.ask = { [weak services] in await owner($0, services) }
    }

    /// What the `--confirm` card shows.
    static func spec(key: String, value: JSONValue?) -> CmuxDialogSpec {
        CmuxPersonConfirmation.spec(title: ConfirmationStrings.userOnlySettingTitle(key), body: body(key: key, value: value),
                                    confirm: ConfirmationStrings.userOnlySettingButton, cancel: ConfirmationStrings.cancel,
                                    otherWay: SettingsSchema.protectedChangeOwnerButton)
    }

    /// SECURITY: Touch ID or the login password, one question at a time.
    private static func owner(_ reason: String, _ services: AppServices?) async -> Bool {
        await services?.wideningGate.confirmOnce { await LocalDeviceOwnerAuthenticator().authenticate(reason: reason) } ?? false
    }

    /// Shows `prompt` on the active window and returns whether the person confirmed it. The sheet of a
    /// person-only change that is no setting (Set Workspace Localhost).
    static func ask(_ prompt: DestructiveConfirmation.Prompt, services: AppServices) async -> Bool {
        guard let window = services.windows.active?.window else { return false }
        // The request may end first (deadline, Ctrl-C): then the sheet goes, answered no.
        guard !Task.isCancelled else { return false }
        let answer = await CmuxDialogCenter.shared.present(DestructiveConfirmation.spec(prompt), in: .window(window))
        return answer.button == DestructiveConfirmation.confirmID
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
