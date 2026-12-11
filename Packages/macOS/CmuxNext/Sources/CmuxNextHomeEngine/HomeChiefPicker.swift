import AppKit
import CmuxNextDesign

/// The Chief popover's pickers (Harness, Model, Effort, Speed): AppKit's own pop-up button (cmux issue 78073:
/// the custom-drawn pill that showed only on hover read as a web control). A ``ThemedPopUpButton``, so the
/// system draws the push bezel's shape, its up and down chevrons, the pressed state and the menu, while its
/// fill and title ink stay readable on the popover's glass in every theme, light and dark
/// (NativeControlContrastAuditTests).
@MainActor
enum HomeChiefPicker {
    /// The regular size, as a form's pickers are: the system's own height for the bezel.
    static let size: NSControl.ControlSize = .regular
    /// The widest a picker grows (its widest item sets its width, as AppKit sizes a pop-up button); a longer
    /// title truncates inside the bezel.
    static let maxWidth: CGFloat = HomeChiefSettingsView.pickerWidth
    /// The row's text size: the picker's title reads as the label beside it does.
    static var font: NSFont { Typography.body }

    /// A new picker, empty until the card fills its menu.
    static func make() -> ThemedPopUpButton {
        let button = ThemedPopUpButton(frame: .zero, pullsDown: false)
        button.isBordered = true
        button.bezelStyle = .push
        button.controlSize = size
        button.font = font
        (button.cell as? NSPopUpButtonCell)?.arrowPosition = .arrowAtBottom
        button.cell?.lineBreakMode = .byTruncatingTail
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(lessThanOrEqualToConstant: maxWidth).isActive = true
        return button
    }
}
