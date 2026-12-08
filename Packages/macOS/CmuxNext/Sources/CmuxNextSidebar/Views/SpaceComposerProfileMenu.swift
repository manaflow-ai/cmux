public import AppKit

/// The Create a Space page's browser profile menu: every profile with the space's checked, then New Profile…. The
/// App gives the profiles and runs the picks; menu items need an object for their target, which this is.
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

    private let pick: (String) -> Void
    private let makeNew: () -> Void

    public init(pick: @escaping (String) -> Void, makeNew: @escaping () -> Void) {
        self.pick = pick
        self.makeNew = makeNew
    }

    public func menu(_ profiles: [Profile]) -> NSMenu {
        let menu = NSMenu()
        for profile in profiles {
            let item = NSMenuItem(title: profile.name, action: #selector(picked(_:)), keyEquivalent: "")
            item.state = profile.isCurrent ? .on : .off
            item.target = self
            item.representedObject = profile.id
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let new = NSMenuItem(title: Strings.spaceComposerNewBrowserProfile, action: #selector(madeNew(_:)), keyEquivalent: "")
        new.target = self
        menu.addItem(new)
        return menu
    }

    @objc private func picked(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        pick(id)
    }

    @objc private func madeNew(_ sender: NSMenuItem) { makeNew() }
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
