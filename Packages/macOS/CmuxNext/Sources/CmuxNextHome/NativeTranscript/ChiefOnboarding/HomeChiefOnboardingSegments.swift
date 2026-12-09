import AppKit
import CmuxNextDesign

/// A segmented picker on Meet Chief's card, as the lab's `.cmux-track`: segments 23 points high, 2 points inside a
/// recessed track with an 8 point radius and 2 points between them; the picked one rises (``HomeChiefOnboardingButton``
/// `.segment`). Effort and the permission mode use it.
final class HomeChiefOnboardingSegments: NSView {
    private(set) var buttons: [HomeChiefOnboardingButton] = []
    private(set) var values: [String] = []
    var onPick: (String) -> Void = { _ in }
    private var scale: CGFloat = 1
    private var ink: (HomeChiefOnboardingInk, NSColor)?

    static let inset: CGFloat = 2
    static let radius: CGFloat = 8

    /// The value shown picked; nil picks none.
    var selected: String? { didSet { for (value, button) in zip(values, buttons) { button.isOn = value == selected } } }
    /// The segment the keyboard is on (a picker's group, ``HomeChiefPickerZone``): it shows as a fill, and Return
    /// picks it. Nil with the keyboard elsewhere.
    var cursor: String? { didSet { for (value, button) in zip(values, buttons) { button.showsFocus = value == cursor } } }

    /// Moves the cursor `delta` segments along; false at an end.
    func moveCursor(_ delta: Int) -> Bool {
        guard let at = values.firstIndex(where: { $0 == cursor }) else {
            cursor = delta < 0 ? values.last : values.first
            return cursor != nil
        }
        let next = min(max(at + delta, 0), values.count - 1)
        guard next != at else { return false }
        cursor = values[next]
        return true
    }

    /// Picks the segment under the cursor.
    func pickCursor() {
        guard isEnabled, let cursor, values.contains(cursor) else { return }
        onPick(cursor)
    }

    /// Off: the segments are dimmed and take no click (an administrator's mode, a harness check under way).
    var isEnabled = true { didSet { for button in buttons { button.isEnabled = isEnabled } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        // The track's radius from the start: the card scales it only when the interface scale changes from 1.
        layer?.cornerRadius = Self.radius
        setAccessibilityElement(true)
        setAccessibilityRole(.radioGroup)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    /// The segments' values and titles; the same list keeps its buttons.
    func setItems(_ items: [(value: String, title: String)]) {
        guard items.map(\.value) != values || items.map(\.title) != buttons.map(\.title) else { return }
        for button in buttons { button.removeFromSuperview() }
        values = items.map(\.value)
        buttons = items.map { item in
            let button = HomeChiefOnboardingButton(style: .segment, title: item.title)
            button.setAccessibilityRole(.radioButton)
            // A segment never takes the keys: in a picker the search field keeps them and a cursor moves here.
            button.takesKeyboard = false
            button.onClick = { [weak self] in self?.onPick(item.value) }
            button.applyScale(scale)
            button.isEnabled = isEnabled
            addSubview(button)
            return button
        }
        let picked = selected
        selected = picked
        let at = cursor
        cursor = at
        if let ink { applyInk(ink.0, hover: ink.1) }
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    func applyScale(_ scale: CGFloat) {
        self.scale = scale
        layer?.cornerRadius = Self.radius * scale
        for button in buttons { button.applyScale(scale) }
        needsLayout = true
    }

    /// The lab's track, raised segment and texts (caller resolves them inside `performWithTheme`).
    func applyInk(_ ink: HomeChiefOnboardingInk, hover: NSColor) { // theme-scoped
        self.ink = (ink, hover)
        layer?.backgroundColor = ink.track.cgColor
        for button in buttons {
            button.applyInk(.init(text: ink.secondary, hoverText: ink.text, hoverFill: ink.hover,
                                  pressedFill: ink.selection, border: ink.separatorStrong))
            button.applySegmentOn(fill: ink.raised, text: ink.text)
        }
    }

    var fittingWidth: CGFloat {
        buttons.reduce(2 * Self.inset * scale) { $0 + $1.fittingWidth } + CGFloat(max(0, buttons.count - 1)) * Self.inset * scale
    }

    var height: CGFloat { (HomeChiefOnboardingButton.height(.segment) + 2 * Self.inset) * scale }

    override var intrinsicContentSize: NSSize { NSSize(width: fittingWidth, height: height) }

    override func layout() {
        super.layout()
        var x = Self.inset * scale
        for button in buttons {
            let w = button.fittingWidth
            button.frame = CGRect(x: x, y: Self.inset * scale, width: w, height: button.height)
            x += w + Self.inset * scale
        }
    }
}
