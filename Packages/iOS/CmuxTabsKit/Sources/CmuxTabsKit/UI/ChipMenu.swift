#if os(iOS)
import SwiftUI
import UIKit

/// The active tab's menu as a native `UIMenu`, opened by a tap on its chip in the top bar (Aziz,
/// 2026-12-03: "clicking the tab item of the browser in the top toolbar shouldn't open the omnibar;
/// it should show the context menu for the tab", for every tab kind). The chip stays a SwiftUI
/// button, so a swipe that starts on it still pages the strip; its tap asks this anchor, a UIKit
/// button under the chip whose primary action is the menu, to present it. The menu is built when it
/// opens (`UIDeferredMenuElement`), not on each frame of a strip drag.
///
/// The anchor takes no touch: the strip's own tap asks it to present (`PagedTabStrip.chipTap`), and
/// an interactive UIKit button under the chip would be what UIKit's hit test finds there. It takes
/// touches only while its menu is up.
struct ChipMenuAnchor: UIViewRepresentable {
    /// Bumped by each tap on the active chip: a new value presents the menu.
    var request: Int
    var groups: () -> [[TabsKitMenuItem]]
    /// Whether the menu came up natively; false: the caller opens its own menu instead.
    var onPresented: (Bool) -> Void

    func makeUIView(context: Context) -> AnchorButton {
        let button = AnchorButton()
        button.lastRequest = request
        button.isUserInteractionEnabled = false
        return button
    }

    func updateUIView(_ button: AnchorButton, context: Context) {
        button.groups = groups
        button.onPresented = onPresented
        if request != button.lastRequest {
            button.lastRequest = request
            // After this update: UIKit presents nothing reliably from inside SwiftUI's view update,
            // and `onPresented` sets the strip's state, which SwiftUI drops during an update.
            DispatchQueue.main.async { button.present() }
        }
    }

    final class AnchorButton: UIButton {
        var groups: () -> [[TabsKitMenuItem]] = { [] }
        var onPresented: (Bool) -> Void = { _ in }
        var lastRequest = 0
        /// The native menu against the caller's own: one per tap, never both (`ChipMenuRace`).
        private var race = ChipMenuRace()

        init() {
            super.init(frame: .zero)
            backgroundColor = .clear
            isAccessibilityElement = false
            accessibilityElementsHidden = true
            showsMenuAsPrimaryAction = true
            menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] done in
                done(Self.elements(self?.groups() ?? []))
            }])
            #if DEBUG
            NotificationCenter.default.addObserver(self, selector: #selector(demoTabMenu(_:)),
                                                   name: TabsKitDemo.tabMenu, object: nil)
            #endif
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        /// Presents the menu from the chip (`performPrimaryAction`, iOS 17.4); a menu UIKit has not
        /// asked for within a moment reports false, so the tap is never lost.
        func present() {
            guard window != nil, !groups().isEmpty else { return onPresented(false) }
            let tap = race.begin()
            // Interactive only for the menu's own presentation and life (see the type's note).
            isUserInteractionEnabled = true
            performPrimaryAction()
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                guard let self, self.race.deadline(tap) else { return }
                self.isUserInteractionEnabled = false
                self.onPresented(false)
            }
        }

        override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                             configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
            // Asked after the caller's own menu opened: no second menu over it.
            guard race.configurationRequested() else { return nil }
            return super.contextMenuInteraction(interaction, configurationForMenuAtLocation: location)
        }

        override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                             willDisplayMenuFor configuration: UIContextMenuConfiguration,
                                             animator: (any UIContextMenuInteractionAnimating)?) {
            super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
            switch race.willDisplay() {
            case .shown:
                onPresented(true)
            case .close:
                // Refused above; a menu UIKit configured from elsewhere still never stays over the
                // caller's. Closed once up: UIKit ignores a dismissal during its own presentation.
                if let animator {
                    animator.addCompletion { interaction.dismissMenu() }
                } else {
                    DispatchQueue.main.async { interaction.dismissMenu() }
                }
            case .ignore:
                break
            }
        }

        override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                             willEndFor configuration: UIContextMenuConfiguration,
                                             animator: (any UIContextMenuInteractionAnimating)?) {
            super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
            isUserInteractionEnabled = false
        }

        #if DEBUG
        /// A recording's scripted tap (`TabsKitDemo.tabMenu`): opens the menu as a tap on the chip
        /// does, or closes it.
        @objc private func demoTabMenu(_ note: Notification) {
            if note.userInfo?[TabsKitDemo.openKey] as? Bool == false {
                contextMenuInteraction?.dismissMenu()
            } else {
                present()
            }
        }
        #endif

        /// One inline section per group, in order; a destructive or disabled item keeps that look.
        static func elements(_ groups: [[TabsKitMenuItem]]) -> [UIMenuElement] {
            groups.filter { !$0.isEmpty }.map { group in
                UIMenu(options: .displayInline, children: group.map { item in
                    var attributes: UIMenuElement.Attributes = []
                    if item.isDestructive { attributes.insert(.destructive) }
                    if !item.isEnabled { attributes.insert(.disabled) }
                    return UIAction(title: item.title, image: UIImage(systemName: item.systemImage),
                                    identifier: UIAction.Identifier("tabs.tabMenu.\(item.id)"), attributes: attributes) { _ in
                        item.action()
                    }
                })
            }
        }
    }
}

#if DEBUG
/// DEBUG choreography for simulator recordings (the app's `-cmux-mobile-demo` scenes): nothing taps
/// the screen there, so a scene posts `tabMenu` to open the active chip's menu the way a tap does
/// (`userInfo[openKey] = false` closes it), and `pageSwipe` to swipe the page sideways the way a
/// finger does (`ContentPaging`).
public struct TabsKitDemo {
    public init() {}
    public static let tabMenu = Notification.Name("CmuxTabsKit.demo.tabMenu")
    public static let openKey = "open"
    /// `userInfo[translationKey]`: the finger's travel in points as a `CGFloat` (negative toward
    /// the leading edge: the next tab); `userInfo[durationKey]`: seconds, a `Double`.
    public static let pageSwipe = Notification.Name("CmuxTabsKit.demo.pageSwipe")
    public static let translationKey = "translation"
    public static let durationKey = "duration"
}
#endif
#endif
