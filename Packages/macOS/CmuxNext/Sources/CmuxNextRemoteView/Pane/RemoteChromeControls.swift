import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// Small AppKit building blocks of the pane chrome: labels, symbols, a
/// borderless text button with a hover fill, and a pill badge.
enum RemoteChrome {
    static func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular, mono: Bool = false) -> ChromeLabel {
        let field = ChromeLabel(labelWithString: text)
        field.font = mono ? .monospacedDigitSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
        field.lineBreakMode = .byTruncatingTail
        field.translatesAutoresizingMaskIntoConstraints = false
        // The pane's bars are sized by their row's fitting size (cx-k9mc).
        field.setContentCompressionResistancePriority(.keepsTextWidth, for: .horizontal)
        return field
    }

    static func wrapping(_ text: String, size: CGFloat, width: CGFloat) -> ChromeLabel {
        let field = ChromeLabel(wrappingLabelWithString: text)
        field.font = .systemFont(ofSize: size)
        field.alignment = .center
        field.preferredMaxLayoutWidth = width
        field.translatesAutoresizingMaskIntoConstraints = false
        field.setContentCompressionResistancePriority(.keepsTextWidth, for: .horizontal)
        return field
    }

    /// The pack icon for SF Symbol `name` (else the symbol) beside a `size`-point label.
    static func symbol(_ name: String, size: CGFloat) -> NSImageView {
        let view = NSImageView(image: NSImage.icon(symbol: name, size: .iconRowSize(forLabelPointSize: size)))
        view.translatesAutoresizingMaskIntoConstraints = false
        view.setContentHuggingPriority(.required, for: .horizontal)
        return view
    }

    static func divider() -> NSView {
        let line = NSView()
        line.wantsLayer = true
        line.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            line.widthAnchor.constraint(equalToConstant: 1),
            line.heightAnchor.constraint(equalToConstant: 16),
        ])
        return line
    }

    static func row(_ views: [NSView], spacing: CGFloat, insets: NSEdgeInsets) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = spacing
        stack.edgeInsets = insets
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }
}

/// A borderless chrome button: optional symbol, title, a hover fill drawn
/// with the theme's hover color (no accent), and an action closure.
final class RemoteChromeButton: NSButton {
    var onPress: (() -> Void)?
    private var hoverFill = NSColor.clear
    private var restingFill = NSColor.clear
    private(set) var cachedTitleKey: (title: String, font: NSFont, text: NSColor)?
    private var isHovering = false {
        didSet { guard isHovering != oldValue else { return }; needsDisplay = true }
    }

    override var title: String {
        didSet { cachedTitleKey = nil }
    }

    init(title: String, symbol: String? = nil, height: CGFloat = 26) {
        super.init(frame: .zero)
        self.title = title
        if let symbol {
            image = NSImage.icon(symbol: symbol, size: .iconRowSize(forLabelPointSize: 11))
            imagePosition = title.isEmpty ? .imageOnly : .imageLeading
            imageHugsTitle = true
        }
        isBordered = false
        bezelStyle = .regularSquare
        font = .systemFont(ofSize: 12, weight: .medium)
        focusRingType = .none
        wantsLayer = true
        layer?.cornerRadius = Metrics.buttonCornerRadius(fitting: CGSize(width: height, height: height))
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: height).isActive = true
        target = self
        action = #selector(pressed)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: base.width + 18, height: base.height)
    }

    /// `fill` is the resting background (a selected segment); hover draws over it.
    func apply(text: NSColor, hover: NSColor, fill: NSColor = .clear) {
        if contentTintColor != text { contentTintColor = text }
        let titleFont = font ?? Typography.system(size: TypeScale.detail, weight: .medium)
        let currentTitle = title
        if cachedTitleKey?.title != currentTitle || cachedTitleKey?.font != titleFont || cachedTitleKey?.text != text {
            cachedTitleKey = (currentTitle, titleFont, text)
            attributedTitle = NSAttributedString(string: currentTitle, attributes: [
                .foregroundColor: text, .font: titleFont,
            ])
        }
        let fillChanged = hoverFill != hover || restingFill != fill
        hoverFill = hover
        restingFill = fill
        if fillChanged || layer?.backgroundColor == nil { updateLayer() }
    }

    nonisolated override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = (isHovering ? hoverFill : restingFill).cgColor
    }

    override func mouseEntered(with event: NSEvent) { isHovering = true }
    override func mouseExited(with event: NSEvent) { isHovering = false }

    @objc private func pressed() { onPress?() }
}
