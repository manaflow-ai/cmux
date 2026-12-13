import AppKit
import CmuxNextDesign

/// Circular 48pt avatar preview button used in ``BrowserProfileCreateCard``.
@MainActor
final class ProfilePreviewButton: ClickableButton {
    private let imageView = NSImageView()
    private var isHovered = false { didSet { updateVisuals() } }
    private var tracking: NSTrackingArea?

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        title = ""
        wantsLayer = true
        layer?.cornerRadius = 24 // radius-allow: circular 48pt avatar preview disc
        layer?.masksToBounds = true
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.imageScaling = .scaleProportionallyUpOrDown
        addSubview(imageView)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 48),
            heightAnchor.constraint(equalToConstant: 48),
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            imageView.topAnchor.constraint(equalTo: topAnchor),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setPreviewImage(_ image: NSImage) {
        imageView.image = image
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateVisuals()
    }

    private func updateVisuals() {
        performWithTheme {
            layer?.borderWidth = isHovered ? 1.5 : 0
            layer?.borderColor = isHovered ? Palette.textPrimary.withAlphaComponent(0.35).cgColor : nil
        }
    }
}

/// Circular color swatch button with concentric selection and hover rings.
@MainActor
final class ProfileColorSwatchButton: ClickableButton {
    let color: GroupColor?
    private let onSelect: (GroupColor?) -> Void
    private let disc = CALayer()
    private let ring = CALayer()
    private var isHovered = false { didSet { refreshAppearance() } }
    private var tracking: NSTrackingArea?
    var isSelectedSwatch = false { didSet { refreshAppearance() } }

    init(color: GroupColor?, onSelect: @escaping (GroupColor?) -> Void) {
        self.color = color
        self.onSelect = onSelect
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        title = ""
        wantsLayer = true
        target = self
        action = #selector(pressed)
        setAccessibilityLabel(color?.rawValue ?? BrowserProfileStrings.createDialogColorNone)
        identifier = NSUserInterfaceItemIdentifier("cmux.browserProfile.create.color.\(color?.rawValue ?? "none")")

        ring.cornerRadius = 11 // radius-allow: circular 22pt color swatch selection ring
        ring.borderWidth = 1.5
        ring.frame = CGRect(x: 0, y: 0, width: 22, height: 22)
        ring.actions = ["borderColor": NSNull(), "hidden": NSNull()]
        layer?.addSublayer(ring)

        disc.cornerRadius = 8 // radius-allow: circular 16pt color swatch disc
        disc.frame = CGRect(x: 3, y: 3, width: 16, height: 16)
        disc.actions = ["backgroundColor": NSNull(), "borderColor": NSNull(), "borderWidth": NSNull()]
        layer?.addSublayer(disc)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 22),
            heightAnchor.constraint(equalToConstant: 22),
        ])
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func pressed() { onSelect(color) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    func refreshAppearance() {
        setAccessibilityValue(isSelectedSwatch ? 1 : 0)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        performWithTheme {
            if let color {
                disc.backgroundColor = color.markColor.cgColor
                disc.borderWidth = 0
            } else {
                disc.backgroundColor = Palette.hoverFill.cgColor
                disc.borderWidth = 1
                disc.borderColor = Palette.textTertiary.withAlphaComponent(0.55).cgColor
            }
            if isSelectedSwatch {
                ring.borderColor = Palette.textPrimary.withAlphaComponent(0.85).cgColor
                ring.isHidden = false
            } else if isHovered {
                ring.borderColor = Palette.textPrimary.withAlphaComponent(0.28).cgColor
                ring.isHidden = false
            } else {
                ring.isHidden = true
            }
        }
    }
}

/// Curated SF Symbol or initial letter tile inside ``BrowserProfileCreateCard``.
@MainActor
final class ProfileIconTileButton: ClickableButton {
    let symbolName: String?
    private let onSelect: (String?) -> Void
    private let glyphView = NSImageView()
    private let initialLabel = NSTextField(labelWithString: "")
    private var isHovered = false { didSet { refreshAppearance() } }
    private var tracking: NSTrackingArea?
    var isSelectedTile = false { didSet { refreshAppearance() } }

    init(symbolName: String?, initialLabel text: String?, onSelect: @escaping (String?) -> Void) {
        self.symbolName = symbolName
        self.onSelect = onSelect
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        title = ""
        wantsLayer = true
        layer?.cornerRadius = Metrics.buttonCornerRadius
        layer?.cornerCurve = .continuous
        target = self
        action = #selector(pressed)
        setAccessibilityLabel(symbolName ?? BrowserProfileStrings.createDialogIconInitial)
        identifier = NSUserInterfaceItemIdentifier("cmux.browserProfile.create.icon.\(symbolName ?? "initial")")

        if let symbolName {
            glyphView.translatesAutoresizingMaskIntoConstraints = false
            let cfg = NSImage.SymbolConfiguration(pointSize: TypeScale.body, weight: TypeScale.emphasis)
            // chrome-icons: allow curated profile symbol choice
            glyphView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
            addSubview(glyphView)
            NSLayoutConstraint.activate([
                glyphView.centerXAnchor.constraint(equalTo: centerXAnchor),
                glyphView.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        } else {
            initialLabel.translatesAutoresizingMaskIntoConstraints = false
            initialLabel.font = .systemFont(ofSize: TypeScale.body, weight: TypeScale.emphasis)
            initialLabel.alignment = .center
            initialLabel.stringValue = text ?? "P"
            addSubview(initialLabel)
            NSLayoutConstraint.activate([
                initialLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
                initialLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setInitialLabel(_ text: String) {
        guard symbolName == nil else { return }
        initialLabel.stringValue = text
    }

    @objc private func pressed() { onSelect(symbolName) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    func refreshAppearance() {
        setAccessibilityValue(isSelectedTile ? 1 : 0)
        performWithTheme {
            if isSelectedTile {
                layer?.backgroundColor = Palette.selectionFill.cgColor
                layer?.borderWidth = 1
                layer?.borderColor = Palette.textPrimary.withAlphaComponent(0.32).cgColor
            } else if isHovered {
                layer?.backgroundColor = Palette.hoverFill.cgColor
                layer?.borderWidth = 0
            } else {
                layer?.backgroundColor = Palette.textPrimary.withAlphaComponent(0.035).cgColor
                layer?.borderWidth = 0
            }
            let ink = isSelectedTile ? Palette.textPrimary : Palette.textSecondary
            glyphView.contentTintColor = ink
            initialLabel.textColor = ink
        }
    }
}
