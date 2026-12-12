import AppKit
import CmuxNextDesign
import CmuxNextDesignTokens

// The UI shell's classic import prompt (`--scene classic-import`): the app's own dialog card (CmuxDialogView) drawing
// the prompt's specs, in English, as ClassicImportPrompt builds them: `before` (the three sentences the person called a
// wall of text, 2026-12-11), `consent` (the list of what comes over, before any classic file is read), `counts` (a
// read save: 8 workspaces, 2 browser tabs, 1 agent session) and `cautions` (classic still open, Cloud VMs left, an
// interrupted run). The words are literal here because the leaf shell links no import module; the drawing is the
// real card's. Built in the shell, so no app module changes and Release builds carry none of it.

@MainActor
final class UiShellClassicImportWindow {
    static let variants = ["before", "consent", "counts", "cautions"]
    private var window: NSWindow?

    func show(variant: String) {
        let card = CmuxDialogView(dialog: .standalone(Self.spec(variant), onPress: { _ in }))
        let root = UiShellWindowBackground(frame: NSRect(x: 0, y: 0, width: 520, height: 520))
        root.addSubview(card)
        NSLayoutConstraint.activate([
            card.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            card.centerYAnchor.constraint(equalTo: root.centerYAnchor),
        ])
        let window = NSWindow(contentRect: root.frame, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Classic import: \(variant)"
        window.isReleasedWhenClosed = false
        window.contentView = root
        window.center()
        window.makeKeyAndOrderFront(nil)
        root.layoutSubtreeIfNeeded()
        self.window = window
    }

    private static let cancel = CmuxDialogButton.cancel("Not Now")
    private static let importButton = CmuxDialogButton(id: "import", title: "Import", role: .default)

    private static func spec(_ variant: String) -> CmuxDialogSpec {
        func row(_ title: String, _ symbol: String) -> CmuxDialogStep { CmuxDialogStep(title: title, state: .done, symbol: symbol) }
        let later = "Classic cmux stays as it is. You can import them later from Settings › Import."
        let title: String, lines: [String], rows: [CmuxDialogStep], notes: [String]
        switch variant {
        case "before":
            return CmuxDialogSpec(title: "Import from classic cmux?",
                                  lines: ["Import your settings, shortcuts, palette history, terminal configuration and saved workspaces.",
                                          "Opening saved workspaces can reconnect SSH hosts, load pages and resume agent chats.",
                                          "You can import them later from Settings › Import."],
                                  buttons: [cancel, importButton], leadsWithIcon: false, identifier: "cmux.dialog.classicImport",
                                  usesNeutralSheetStyle: true)
        case "counts":
            title = "Import your classic cmux workspaces?"
            lines = ["From cmux, saved today at 1:47 PM."]
            rows = [row("8 workspaces", "square.grid.2x2"), row("1 agent session, resumed in its terminal", "arrow.clockwise"),
                    row("2 browser tabs", "globe")]
            notes = [later]
        case "cautions":
            title = "Import your classic cmux workspaces?"
            lines = ["From cmux NIGHTLY, autosaved today at 9:05 AM."]
            rows = [row("12 workspaces", "square.grid.2x2"), row("4 agent sessions, resumed in their terminals", "arrow.clockwise"),
                    row("6 browser tabs", "globe"), row("2 SSH workspaces", "network")]
            notes = ["cmux NIGHTLY is still open, so this is its last autosave. Quit it first to bring its latest state.",
                     "2 Cloud VM workspaces stay in classic cmux.",
                     "3 workspaces left by an interrupted import close first, and their terminals end.", later]
        default:
            title = "Import from classic cmux?"
            lines = []
            rows = [row("Workspaces, with their splits and tabs", "square.grid.2x2"),
                    row("Terminals in their folders, with their scrollback", "terminal"),
                    row("Agent sessions, resumed in their terminals", "arrow.clockwise"),
                    row("Browser tabs and SSH hosts", "globe"), row("Settings, shortcuts and palette history", "gearshape")]
            notes = [later]
        }
        return CmuxDialogSpec(title: title, lines: lines, fields: [.steps(rows)] + notes.map { .note($0, danger: false) },
                              buttons: [cancel, importButton], leadsWithIcon: false, identifier: "cmux.dialog.classicImport",
                              usesNeutralSheetStyle: true)
    }
}
