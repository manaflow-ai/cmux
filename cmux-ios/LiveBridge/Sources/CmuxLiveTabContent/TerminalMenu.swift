import CmuxMobileTerminal
import CmuxWorkspacesFeature

/// The rows a terminal adds to the top of its tab's page menu.
///
/// The keyboard toggle and Ctrl-C live on the key bar, and Back leaves the workspace, so the menu
/// does not repeat them.
@MainActor
enum TerminalMenu {
    /// - Parameters:
    ///   - restartShell: for a tab whose shell ended and whose Mac lets this phone change its
    ///     tabs, the Mac's Restart Shell Here; nil otherwise (no row).
    ///   - showDevices: for a terminal on its Mac's session, opens Connected Devices; nil
    ///     otherwise (no row).
    ///   - fitsToPhone: for a terminal on its Mac's session, whether its program resizes the Mac's
    ///     terminal to the phone; nil for a stand-in or a scripted terminal (no row).
    ///   - setFitToPhone: flips it for the program, and applies it to this tab now.
    static func actions(
        model: TerminalModel, restartShell: (@MainActor () -> Void)?, showDevices: (@MainActor () -> Void)?,
        fitsToPhone: Bool?, setFitToPhone: @escaping @MainActor (Bool) -> Void
    ) -> [TabContentAction] {
        var actions: [TabContentAction] = []
        // The Mac shows Restart Shell Here only on a tab whose shell ended.
        if let restartShell {
            actions.append(TabContentAction(title: ShellEnded.restartTitle, symbol: ShellEnded.restartSymbol, perform: restartShell))
        }
        // A Mac terminal: who shows it, the size each asks for, and the Mac's sizing policy.
        if let showDevices {
            actions.append(TabContentAction(title: "Connected Devices…", symbol: "laptopcomputer.and.iphone", perform: showDevices))
        }
        // One tap away and remembered per program: on, the Mac's terminal resizes to the phone;
        // off, the Mac keeps its columns and the phone wraps the rows itself.
        if let fits = fitsToPhone {
            actions.append(TabContentAction(title: "Fit to Phone", symbol: fits ? "checkmark" : "iphone") { setFitToPhone(!fits) })
        }
        return actions + [
            TabContentAction(title: "Files and Links", symbol: "folder") { model.showFilesAndLinks() },
            TabContentAction(title: "Paste", symbol: "doc.on.clipboard") { model.paste() },
            TabContentAction(title: "Find…", symbol: "magnifyingglass") { model.showFind() },
            // The Mac's Clear Screen and Scrollback: the Mac clears the terminal, scrollback
            // included, on the Mac and every phone, not a Ctrl-L to the shell.
            TabContentAction(title: "Clear", symbol: "clear", isEnabled: model.canClearScreenAndScrollback) {
                model.clearScreenAndScrollback()
            },
            // The Mac's Toggle Copy Mode by touch: the cursor's row selected; the handles move it.
            TabContentAction(title: "Select Text…", symbol: "character.cursor.ibeam", isEnabled: model.canSelectText) {
                model.selectText()
            },
            TabContentAction(title: "Select All", symbol: "selection.pin.in.out") { model.selectAll() },
            TabContentAction(title: "Send Text…", symbol: "text.cursor", isEnabled: model.connectionState.isAttached) {
                model.showSendText()
            },
            TabContentAction(title: "Scroll to Top", symbol: "arrow.up.to.line", isEnabled: !model.isTUI) { model.scrollToTop() },
            TabContentAction(title: "Scroll to Bottom", symbol: "arrow.down.to.line", isEnabled: model.isScrolledUp) { model.scrollToBottom() },
        ]
    }
}
