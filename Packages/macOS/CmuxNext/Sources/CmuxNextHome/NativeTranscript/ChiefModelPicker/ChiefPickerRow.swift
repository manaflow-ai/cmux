import AppKit
import CmuxNextDesign

/// One entry of a picker list: a model or a reasoning level. `id` is the value the pick sends ("" for Default).
struct ChiefPickerEntry: Identifiable, Equatable {
    var id: String
    var title: String
    /// A quiet trailing word ("Default").
    var detail: String?
    var isSelected: Bool
}

/// One row: its title, an optional quiet detail, and a check when it is the picked one. The pointer and the keys
/// share one highlight (the list's), drawn as a pill inset from the card so its radius is concentric.
final class ChiefPickerRow: NSView {
    let entry: ChiefPickerEntry
    private let title = ChromeLabel(labelWithString: "")
    private let detail = ChromeLabel(labelWithString: "")
    private let check = NSImageView()
    private var ink = HomeChiefOnboardingInk.dark
    var isHighlighted = false { didSet { if isHighlighted != oldValue { paint() } } }
    var onHover: () -> Void = {}
    var onClick: () -> Void = {}
    var radius: CGFloat = 7 { didSet { layer?.cornerRadius = radius } }

    static let height: CGFloat = 28

    init(entry: ChiefPickerEntry) {
        self.entry = entry
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = radius
        title.stringValue = entry.title
        title.lineBreakMode = .byTruncatingTail
        title.font = .systemFont(ofSize: TypeScale.Base.body, weight: entry.isSelected ? TypeScale.emphasis : TypeScale.regular)
        detail.stringValue = entry.detail ?? ""
        detail.isHidden = entry.detail == nil
        detail.font = .systemFont(ofSize: TypeScale.Base.caption)
        check.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)
        check.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        check.isHidden = !entry.isSelected
        for label in [title, detail] { label.isSelectable = false; label.setAccessibilityElement(false) }
        for view in [title, detail, check] as [NSView] { addSubview(view) }
        setAccessibilityElement(true)
        setAccessibilityRole(.menuItem)
        setAccessibilityLabel(entry.title)
        setAccessibilitySelected(entry.isSelected)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    func applyInk(_ ink: HomeChiefOnboardingInk) { // theme-scoped
        self.ink = ink
        paint()
    }

    private func paint() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = (isHighlighted ? ink.selection : NSColor.clear).cgColor
        CATransaction.commit()
        title.textColor = ink.text
        detail.textColor = ink.tertiary
        check.contentTintColor = ink.blue
    }

    override func layout() {
        super.layout()
        let pad: CGFloat = 9, checkSide: CGFloat = 14
        check.frame = CGRect(x: bounds.width - pad - checkSide, y: (bounds.height - checkSide) / 2, width: checkSide, height: checkSide)
        let detailWidth = detail.isHidden ? 0 : ceil(detail.naturalSize.width)
        let trailing = bounds.width - pad - checkSide - 6
        if !detail.isHidden {
            let size = detail.naturalSize
            detail.frame = CGRect(x: trailing - detailWidth, y: (bounds.height - size.height) / 2, width: detailWidth, height: size.height)
        }
        let size = title.naturalSize
        let width = max(0, (detail.isHidden ? trailing : trailing - detailWidth - 8) - pad)
        title.frame = CGRect(x: pad, y: (bounds.height - size.height) / 2, width: min(ceil(size.width), width), height: size.height)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { onHover() }
    override func mouseMoved(with event: NSEvent) { if !isHighlighted { onHover() } }
    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick() }
    }

    override func accessibilityPerformPress() -> Bool {
        onClick()
        return true
    }
}
