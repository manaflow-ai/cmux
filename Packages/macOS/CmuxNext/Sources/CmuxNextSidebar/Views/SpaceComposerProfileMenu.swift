public import AppKit
import CmuxNextActions

/// The Create a Space page's browser profile menu: every profile with the space's checked, then New Profile…. The
/// App gives the profiles and runs the picks. The rows are actions of the menu's own registry: `makeMenuItem` builds
/// them and the registry runs them, with no selector of their own (check-menu-actions.py). Not the app's registry:
/// there they would join the palette and the control catalog as bare profile names.
@MainActor
public final class SpaceComposerProfileMenu: NSObject {
    public struct Profile {
        public let id: String
        public let name: String
        public let isCurrent: Bool
        public init(id: String, name: String, isCurrent: Bool) {
            self.id = id
            self.name = name
            self.isCurrent = isCurrent
        }
    }

    static let newProfileActionID = ActionID(rawValue: "spaceComposer.browserProfile.new")

    private let pick: (String) -> Void
    private let makeNew: () -> Void
    /// The last built menu's rows. Its rows' target holds it weakly; the menu object keeps it.
    private(set) var registry = ActionRegistry()

    public init(pick: @escaping (String) -> Void, makeNew: @escaping () -> Void) {
        self.pick = pick
        self.makeNew = makeNew
    }

    static func pickActionID(of profileID: String) -> ActionID {
        ActionID(rawValue: "spaceComposer.browserProfile.pick.\(profileID)")
    }

    public func menu(_ profiles: [Profile]) -> NSMenu {
        // A fresh registry each time: a profile renamed or removed since the last menu leaves no row behind.
        let registry = ActionRegistry()
        self.registry = registry
        let menu = NSMenu()
        for profile in profiles {
            let id = profile.id
            registry.register(Action(id: Self.pickActionID(of: id), title: profile.name) { [pick] in pick(id) })
            guard let item = registry.makeMenuItem(for: Self.pickActionID(of: id)) else { continue }
            item.state = profile.isCurrent ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        registry.register(Action(id: Self.newProfileActionID, title: Strings.spaceComposerNewBrowserProfile) { [makeNew] in makeNew() })
        if let new = registry.makeMenuItem(for: Self.newProfileActionID) { menu.addItem(new) }
        return menu
    }
}

extension SpaceComposerView {
    /// A space icon as the page's icon slot draws it: an SF Symbol name, else the text (an emoji) drawn to an image.
    public static func iconImage(_ icon: String?) -> NSImage? {
        guard let icon, !icon.isEmpty else { return nil }
        if let symbol = NSImage(systemSymbolName: icon, accessibilityDescription: nil) {
            return symbol.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .medium))
        }
        guard icon.count <= 2 else { return nil }
        let text = NSAttributedString(string: icon, attributes: [.font: NSFont.systemFont(ofSize: 13)])
        let size = text.size()
        return NSImage(size: size, flipped: false) { rect in
            text.draw(in: rect)
            return true
        }
    }
}
