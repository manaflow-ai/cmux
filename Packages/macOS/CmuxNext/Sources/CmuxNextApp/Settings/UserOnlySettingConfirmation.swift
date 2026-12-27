import AppKit
import CmuxNextAgentPane
import CmuxNextDesign
import CmuxNextSettings

/// The native sheet for `cmux settings set <user-only key> <value> --confirm` (SECURITY,
/// agent_settable): it names the key and the value and needs a real click or key in the app, so
/// an agent in a terminal cannot answer it. No window to attach to means no, as a declined sheet.
@MainActor
enum UserOnlySettingConfirmation {
    static func install(_ settings: SettingsController, services: AppServices) {
        settings.userOnlyConfirmation = { [weak services] key, value in
            guard let services else { return false }
            // SECURITY: a security setting's confirm counts only from the person's own input (``SettingsSchema/needsPersonHere(_:)``).
            let confirmed = await ask(prompt(key: key, value: value), services: services), personOnly = SettingsSchema.needsPersonHere(CmuxConfigFile.keyPath(from: key))
            return confirmed && personOnly ? await personHere(SettingsSchema.protectedChangeReason([key]), services) : confirmed
        }
        settings.personGate.ask = { [weak services] reason in if let services { await personHere(reason, services) } else { false } }
    }

    static func spec(key: String, value: JSONValue?) -> CmuxDialogSpec { DestructiveConfirmation.spec(prompt(key: key, value: value)) }
    static func prompt(key: String, value: JSONValue?) -> DestructiveConfirmation.Prompt { .init(title: ConfirmationStrings.userOnlySettingTitle(key), body: body(key: key, value: value), button: ConfirmationStrings.userOnlySettingButton) }

    /// SECURITY: the person's own click or key makes this choice, else Touch ID or the login password (assistive technology).
    private static func personHere(_ reason: String, _ services: AppServices) async -> Bool {
        if services.personInput.backsChoice(NSApp.currentEvent) { return true }
        return await services.wideningGate.confirmOnce { await LocalDeviceOwnerAuthenticator().authenticate(reason: reason) }
    }

    /// Shows `prompt` on the active window and returns whether the person
    /// confirmed it. Also the sheet of other person-only changes a command
    /// asks for (Set Workspace Localhost).
    static func ask(_ prompt: DestructiveConfirmation.Prompt, services: AppServices) async -> Bool {
        guard let window = services.windows.active?.window else { return false }
        // The request may end first (deadline, Ctrl-C): then the sheet goes, answered no.
        guard !Task.isCancelled else { return false }
        let shown = ShownDialog()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                shown.id = CmuxDialogCenter.shared.present(DestructiveConfirmation.spec(prompt), in: .window(window)) {
                    continuation.resume(returning: $0.button == DestructiveConfirmation.confirmID)
                }
            }
        } onCancel: {
            Task { @MainActor in if let id = shown.id { _ = CmuxDialogCenter.shared.dismiss(id) } }
        }
    }

    /// The sheet's dialog id, for a dismissal when the request ends first.
    @MainActor final class ShownDialog: Sendable {
        var id: Int?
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
