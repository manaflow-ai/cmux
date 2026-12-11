import AppKit
import CmuxNextDesign

/// A 1-pixel physical hairline divider for the Chief Settings V3 minimal control card, with optional
/// horizontal inset and vertical breathing room. Follows theme changes live.
@MainActor
final class HomeChiefHairlineView: NSView {
    private let line = NSView()
    private var heightConstraint: NSLayoutConstraint?

    init(horizontalInset: CGFloat = 8, verticalMargin: CGFloat = 5) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(false)
        line.wantsLayer = true
        line.translatesAutoresizingMaskIntoConstraints = false
        addSubview(line)
        let height = line.heightAnchor.constraint(equalToConstant: 0.5)
        heightConstraint = height
        NSLayoutConstraint.activate([
            height,
            line.leadingAnchor.constraint(equalTo: leadingAnchor, constant: horizontalInset),
            line.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -horizontalInset),
            line.topAnchor.constraint(equalTo: topAnchor, constant: verticalMargin),
            line.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -verticalMargin),
        ])
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTheme()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    private func applyTheme() {
        let scale = window?.backingScaleFactor ?? 2
        heightConstraint?.constant = Metrics.lineWidth(1 / scale)
        performWithTheme {
            line.layer?.backgroundColor = Palette.separator.cgColor
        }
    }
}

/// A quiet V3 micro section header (`Connections`, `Automations`) aligned with the row labels.
@MainActor
final class HomeChiefMicroHeader: NSView {
    let label: ThemedLabel

    init(_ title: String, horizontalInset: CGFloat = 8) {
        label = ThemedLabel(labelWithString: title)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        label.font = Typography.system(size: TypeScale.caption, weight: TypeScale.emphasis)
        label.ink = .tertiary
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: horizontalInset),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -horizontalInset),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}

/// A hoverable borderless-at-rest row for the V3 minimal control card (`Harness`, `Model`, `Effort`,
/// `Speed`, `Primary Chief`, Connections, Automations). Keeps `control` as a direct
/// subview so callers checking `control.superview` hide and show the whole row cleanly.
@MainActor
final class HomeChiefQuietRowView: NSView {
    static let minHeight: CGFloat = 34
    /// A row in one of the popover's lists (``HomeChiefFormGroup/init(list:)``): a regular pop-up button and
    /// the system's spacing around it, as a popover's form row.
    static let cardHeight: CGFloat = 32
    static let horizontalPadding: CGFloat = 8
    static let verticalPadding: CGFloat = 3

    let label = ThemedLabel(labelWithString: "")
    /// False in a card: the row lifts its picker's ink on hover, with no fill (Messages' info rows).
    var showsHoverFill = true {
        didSet { applyTheme() }
    }
    /// The row's picker: a click anywhere on the row opens its menu, as a form row's does.
    private weak var pickerChild: NSPopUpButton?
    private var hover: PointerHover?
    private var isHovering = false {
        didSet {
            guard isHovering != oldValue else { return }
            applyTheme()
        }
    }

    /// Wraps a note/hint view with horizontal padding aligned to quiet row labels.
    static func inset(_ content: NSView, horizontal: CGFloat = horizontalPadding, top: CGFloat = 2, bottom: CGFloat = 4,
                      hidden: Bool = true) -> NSView {
        let wrap = NSView()
        wrap.translatesAutoresizingMaskIntoConstraints = false
        wrap.isHidden = hidden
        content.translatesAutoresizingMaskIntoConstraints = false
        wrap.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: wrap.leadingAnchor, constant: horizontal),
            content.trailingAnchor.constraint(equalTo: wrap.trailingAnchor, constant: -horizontal),
            content.topAnchor.constraint(equalTo: wrap.topAnchor, constant: top),
            content.bottomAnchor.constraint(equalTo: wrap.bottomAnchor, constant: -bottom),
        ])
        return wrap
    }

    init(title: String, control: NSView, minHeight: CGFloat = HomeChiefQuietRowView.minHeight) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = Metrics.buttonCornerRadius
        layer?.cornerCurve = .continuous
        label.stringValue = title
        label.font = Typography.body
        label.ink = .primary
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        control.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        addSubview(control)
        if let picker = control as? NSPopUpButton {
            pickerChild = picker
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(greaterThanOrEqualToConstant: minHeight),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.horizontalPadding),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            control.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.horizontalPadding),
            control.centerYAnchor.constraint(equalTo: centerYAnchor),
            control.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 8),
            control.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: Self.verticalPadding),
            control.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -Self.verticalPadding),
        ])
        hover = PointerHover(self) { [weak self] hovering in
            self?.isHovering = hovering
        }
        applyTheme()
    }

    /// A row of one of the popover's lists: 32 pt high, no hover fill (the picker is the control).
    static func card(title: String, control: NSView) -> HomeChiefQuietRowView {
        let row = HomeChiefQuietRowView(title: title, control: control, minHeight: cardHeight)
        row.showsHoverFill = false
        return row
    }

    /// A multi-line hoverable row with arbitrary leading and trailing views (Connections, Automations).
    init(leading: NSView, trailing: NSView, minHeight: CGFloat = 36) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = Metrics.buttonCornerRadius
        layer?.cornerCurve = .continuous
        leading.translatesAutoresizingMaskIntoConstraints = false
        trailing.translatesAutoresizingMaskIntoConstraints = false
        addSubview(leading)
        addSubview(trailing)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(greaterThanOrEqualToConstant: minHeight),
            leading.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.horizontalPadding),
            leading.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 5),
            leading.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -5),
            leading.centerYAnchor.constraint(equalTo: centerYAnchor),
            trailing.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.horizontalPadding),
            trailing.centerYAnchor.constraint(equalTo: centerYAnchor),
            trailing.leadingAnchor.constraint(greaterThanOrEqualTo: leading.trailingAnchor, constant: 8),
        ])
        hover = PointerHover(self) { [weak self] hovering in
            self?.isHovering = hovering
        }
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func mouseDown(with event: NSEvent) {
        if let picker = pickerChild, picker.isEnabled {
            picker.performClick(nil)
            return
        }
        super.mouseDown(with: event)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTheme()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    private func applyTheme() {
        layer?.cornerRadius = Metrics.buttonCornerRadius
        performWithTheme {
            let fill: NSColor? = isHovering && showsHoverFill && DesignSettings.shared.showsHoverFills ? Palette.hoverFill : nil
            layer?.backgroundColor = fill?.cgColor
        }
    }
}
