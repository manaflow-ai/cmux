#if canImport(UIKit) && !os(watchOS) && !os(tvOS)
public import SwiftUI
public import UIKit

/// A clear button over a SwiftUI label that opens a menu built once, as it opens.
///
/// SwiftUI's `Menu` hands UIKit a new menu whenever anything its content reads changes, also while it is
/// open: the rows cross-fade, the list jumps back to its first row, and the finger loses its row (issue
/// 89369). Here the menu is read at the press (``Control``), and nothing the owner publishes afterwards
/// reaches it; a change shows the next time it opens. The button itself stays one view for as long as its
/// label does, so the menu keeps its anchor.
///
///     label.accessibilityHidden(true).overlay { StillMenuButton(label: "Model", identifier: "…") { menu() } }
public struct StillMenuButton: UIViewRepresentable {
    let label: String
    let value: String?
    let identifier: String
    let menu: @MainActor () -> UIMenu

    public init(label: String, value: String? = nil, identifier: String, menu: @escaping @MainActor () -> UIMenu) {
        self.label = label
        self.value = value
        self.identifier = identifier
        self.menu = menu
    }

    public func makeUIView(context: Context) -> Control { Control() }

    public func updateUIView(_ control: Control, context: Context) {
        control.build = menu
        control.isEnabled = context.environment.isEnabled
        control.accessibilityLabel = label
        control.accessibilityValue = value
        control.accessibilityIdentifier = identifier
    }

    public func sizeThatFits(_ proposal: ProposedViewSize, uiView: Control, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    public final class Control: UIButton {
        /// The menu for the next press. Setting it never touches an open menu.
        public internal(set) var build: (@MainActor () -> UIMenu)?

        init() {
            super.init(frame: .zero)
            showsMenuAsPrimaryAction = true
            // Rows in source order, also in a menu that opens upward.
            preferredMenuElementOrder = .fixed
            // A button with no menu takes no menu press; the real one is read at the press.
            menu = UIMenu()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override public func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                                    configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
            if let build { menu = build() }
            return super.contextMenuInteraction(interaction, configurationForMenuAtLocation: location)
        }
    }
}
#endif
