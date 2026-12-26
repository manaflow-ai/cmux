public import AppKit

/// A menu row that runs a closure.
final class ClassicCloudMenuItem: NSMenuItem {
    private var run: () -> Void = {}

    convenience init(title: String, symbol: String, run: @escaping () -> Void) {
        self.init(title: title, action: #selector(press), keyEquivalent: "")
        self.run = run
        target = self
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    }

    /// AppKit copies menu rows; the copy runs the same closure.
    override func copy(with zone: NSZone? = nil) -> Any {
        let copy = super.copy(with: zone)
        if let item = copy as? ClassicCloudMenuItem {
            item.run = run
            item.target = item
        }
        return copy
    }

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
