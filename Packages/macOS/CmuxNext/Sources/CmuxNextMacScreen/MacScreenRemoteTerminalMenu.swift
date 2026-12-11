import AppKit
import CmuxNextDesign

/// More › Open Terminal on NAME and Run Command on NAME… (Leo, 2026-11-29: "we should be able to just send
/// commands to the remote machine by default, mac or linux or windows"). Both are in every look's More
/// menu, in a Full Control session only (``MacScreenPaneModel/offersTerminal``); the app opens the
/// terminal on that machine's own route, where the machine decides.
@MainActor
enum MacScreenRemoteTerminalMenu {
    /// The items' ids, for probes and tests.
    static let openID = "macScreen.openTerminal"
    static let runID = "macScreen.runCommand"

    /// Adds the two items, after a separator, when the session offers them.
    static func add(to menu: NSMenu, model: MacScreenPaneModel, actions: MacScreenChromeActions, window: NSWindow?) {
        guard model.offersTerminal else { return }
        let name = model.name
        menu.addItem(.separator())
        let open = NSMenuItem.macScreen(String(format: L.t("macScreen.toolbar.openTerminal", "Open Terminal on %@"), name)) {
            actions.openTerminal(nil)
        }
        open.setAccessibilityIdentifier(openID)
        menu.addItem(open)
        let run = NSMenuItem.macScreen(String(format: L.t("macScreen.toolbar.runCommand", "Run Command on %@…"), name)) {
            // The cmux dialog asks in the tab's window; a blank line or Cancel runs nothing.
            CmuxDialogCenter.shared.present(commandSpec(name: name), in: window.map(CmuxDialogScope.window) ?? .app) { answer in
                guard !answer.isCancel, let line = cleaned(answer.text(fieldID) ?? "") else { return }
                actions.openTerminal(line)
            }
        }
        run.setAccessibilityIdentifier(runID)
        menu.addItem(run)
    }

    /// The command field's id.
    static let fieldID = "command"

    /// Run Command's dialog: one line, Run and Cancel.
    static func commandSpec(name: String) -> CmuxDialogSpec {
        CmuxDialogSpec(title: String(format: L.t("macScreen.runCommand.title", "Run a command on %@"), name),
                       lines: [L.t("macScreen.runCommand.detail", "It runs in a new terminal on that machine, where its output stays.")],
                       fields: [.text(fieldID, placeholder: L.t("macScreen.runCommand.placeholder", "Command"))],
                       buttons: [.cancel(), CmuxDialogButton(id: "run", title: L.t("macScreen.runCommand.run", "Run"), role: .default)],
                       identifier: "cmux.dialog.macScreen.runCommand")
    }

    /// One line as typed, trimmed; nil when blank.
    nonisolated static func cleaned(_ text: String) -> String? {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return line.isEmpty ? nil : line
    }
}
