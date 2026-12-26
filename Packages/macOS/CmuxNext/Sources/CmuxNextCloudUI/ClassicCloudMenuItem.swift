public import AppKit

/// A menu row that runs a closure.
final class ClassicCloudMenuItem: NSMenuItem {
    private let run: () -> Void

    init(title: String, symbol: String, run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(press), keyEquivalent: "")
        target = self
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("made in code") }

    @objc private func press() { run() }
}

/// The rows of the team menu that open the pane's own dialogs.
extension ClassicCloudController {
    public static func signedInAs(_ email: String) -> String { ClassicCloudStrings.signedInAs(email) }
    public static func inviteItem(_ run: @escaping () -> Void) -> NSMenuItem {
        ClassicCloudMenuItem(title: ClassicCloudStrings.invitePeople, symbol: "person.badge.plus", run: run)
    }
    public static func createTeamItem(_ run: @escaping () -> Void) -> NSMenuItem {
        ClassicCloudMenuItem(title: ClassicCloudStrings.createTeamMenu, symbol: "person.3", run: run)
    }
}
