public import AppKit

/// A menu row that runs a closure (it is its own target, so the menu keeps it alive; AppKit calls menu actions on the main
/// thread).
nonisolated final class ClassicCloudMenuItem: NSMenuItem {
    private var run: (@MainActor @Sendable () -> Void)?

    /// Convenience, so the row keeps NSMenuItem's designated initializers, which AppKit's own copy of a menu calls.
    convenience init(title: String, symbol: String, run: @escaping @MainActor @Sendable () -> Void) {
        self.init(title: title, action: #selector(ClassicCloudMenuItem.fire), keyEquivalent: "")
        self.run = run
        target = self
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    }

    /// A copy runs the same closure, targeting itself.
    override func copy(with zone: NSZone? = nil) -> Any {
        let copy = super.copy(with: zone)
        if let item = copy as? ClassicCloudMenuItem {
            item.run = run
            if target === self { item.target = item }
        }
        return copy
    }

    @objc private func fire() {
        guard let run, Thread.isMainThread else { return } // main-proof: returns off the main thread
        MainActor.assumeIsolated { run() } // main-proof: guarded by Thread.isMainThread above
    }
}

/// The rows of the team menu that open the pane's own dialogs.
extension ClassicCloudController {
    public static func signedInAs(_ email: String) -> String { ClassicCloudStrings.signedInAs(email) }
    public static func inviteItem(_ run: @escaping @MainActor @Sendable () -> Void) -> NSMenuItem {
        ClassicCloudMenuItem(title: ClassicCloudStrings.invitePeople, symbol: "person.badge.plus", run: run)
    }
    public static func createTeamItem(_ run: @escaping @MainActor @Sendable () -> Void) -> NSMenuItem {
        ClassicCloudMenuItem(title: ClassicCloudStrings.createTeamMenu, symbol: "person.3", run: run)
    }
}
