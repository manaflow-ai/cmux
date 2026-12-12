public import AppKit

/// Draws an ``IPhoneSetupGuide``: a title, then the three ways as alternatives ("or" between them), each with its
/// state, what it is, the steps left (done, now, later), the Mac-side button and Use This; a footer with the
/// driver setting, Check Again and Done. It holds no state of its own: ``show(_:)`` redraws from the model.
@MainActor
public final class IPhoneSetupGuideView: NSView {
    public static let width: CGFloat = 440

    public var onUse: (IPhoneDriverSetting) -> Void = { _ in }
    public var onStep: (IPhoneSetupGuide.MacStep) -> Void = { _ in }
    public var onCheckAgain: () -> Void = {}
    public var onDone: () -> Void = {}

    private let stack = NSStackView()
    private var buttonActions: [ObjectIdentifier: () -> Void] = [:]
    /// The last step's failure, one short sentence (``PhoneErrorCopy``), shown under the title until the next check.
    public var notice: String? {
        didSet { if let guide { show(guide) } }
    }
    public private(set) var guide: IPhoneSetupGuide?

    public init(_ guide: IPhoneSetupGuide? = nil) {
        super.init(frame: .zero)
        setAccessibilityIdentifier("phone.setupGuide")
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 18, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthAnchor.constraint(equalToConstant: Self.width),
        ])
        if let guide { show(guide) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override public var isFlipped: Bool { true }

    public func show(_ guide: IPhoneSetupGuide) {
        self.guide = guide
        buttonActions = [:]
        for view in stack.arrangedSubviews { stack.removeArrangedSubview(view); view.removeFromSuperview() }
        let inner = Self.width - 40
        add(label(IPhoneSetupStrings.title, size: 17, weight: .bold), width: inner)
        let subtitle = guide.phoneName.map(IPhoneSetupStrings.forPhone) ?? IPhoneSetupStrings.noPhone
        add(label(subtitle, size: 12, color: .secondaryLabelColor), width: inner)
        add(label(IPhoneSetupStrings.intro, size: 12, color: .secondaryLabelColor), width: inner)
        if let notice { add(label(notice, size: 12, color: .systemOrange), width: inner) }
        for (index, section) in guide.sections.enumerated() {
            if index > 0 { add(orDivider(width: inner), width: inner) }
            add(card(section, guide: guide, width: inner), width: inner)
        }
        add(footer(guide, width: inner), width: inner)
        add(label(IPhoneSetupStrings.simulatorFootnote, size: 11, color: .tertiaryLabelColor), width: inner)
    }

    private func add(_ view: NSView, width: CGFloat) {
        stack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalToConstant: width).isActive = true
    }

    // MARK: pieces

    private func card(_ section: IPhoneSetupGuide.Section, guide: IPhoneSetupGuide, width: CGFloat) -> NSView {
        let box = NSStackView()
        box.orientation = .vertical
        box.alignment = .leading
        box.spacing = 6
        box.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        box.wantsLayer = true
        box.layer?.cornerRadius = 10
        box.layer?.cornerCurve = .continuous
        box.layer?.borderWidth = 1
        box.setAccessibilityIdentifier("phone.setupGuide.\(section.way.rawValue)")
        let textWidth = width - 28
        let icon = NSImageView(image: NSImage(systemSymbolName: Self.symbol(section.way), accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 15, weight: .medium)
        icon.contentTintColor = .labelColor
        let name = label(IPhoneSetupStrings.name(section.way), size: 14, weight: .semibold)
        let badge = self.badge(section.state)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [icon, name, spacer, badge])
        header.orientation = .horizontal
        header.spacing = 8
        box.addArrangedSubview(header)
        header.widthAnchor.constraint(equalToConstant: textWidth).isActive = true
        let summary = label(IPhoneSetupStrings.summary(section.way), size: 12, color: .secondaryLabelColor)
        summary.preferredMaxLayoutWidth = textWidth
        box.addArrangedSubview(summary)
        if case .unavailable(let why) = section.state {
            let line = label(why, size: 12, color: .secondaryLabelColor)
            line.preferredMaxLayoutWidth = textWidth
            box.addArrangedSubview(line)
        }
        for step in section.steps where !(section.isReady && step.state == .done) {
            box.addArrangedSubview(stepRow(step, width: textWidth))
        }
        if let note = section.note, !section.isReady {
            let line = label(note, size: 11, color: .tertiaryLabelColor)
            line.preferredMaxLayoutWidth = textWidth
            box.addArrangedSubview(line)
        }
        var buttons: [NSView] = []
        if let step = section.action {
            buttons.append(button(IPhoneSetupStrings.button(step), primary: true, id: "step.\(step.rawValue)") { [weak self] in self?.onStep(step) })
        }
        let driver = section.way.driver
        let pick = button(section.chosen ? IPhoneSetupStrings.using : IPhoneSetupStrings.useThis, primary: false,
                          id: "use.\(driver.rawValue)") { [weak self] in self?.onUse(IPhoneDriverSetting(driver)) }
        (pick as? NSButton)?.isEnabled = !section.chosen
        buttons.append(pick)
        if !buttons.isEmpty {
            let row = NSStackView(views: buttons)
            row.orientation = .horizontal
            row.spacing = 8
            box.setCustomSpacing(10, after: box.arrangedSubviews.last ?? header)
            box.addArrangedSubview(row)
        }
        let accent = section.chosen || section.state == .active
        box.layer?.borderColor = (accent ? NSColor.controlAccentColor.withAlphaComponent(0.7) : NSColor.separatorColor).cgColor
        box.layer?.backgroundColor = NSColor.quaternaryLabelColor.withAlphaComponent(0.06).cgColor
        return box
    }

    private func stepRow(_ step: IPhoneSetupGuide.Step, width: CGFloat) -> NSView {
        let (symbol, tint): (String, NSColor) = switch step.state {
        case .done: ("checkmark.circle.fill", .systemGreen)
        case .current: ("arrow.right.circle.fill", .systemOrange)
        case .todo: ("circle", .tertiaryLabelColor)
        }
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        icon.symbolConfiguration = .init(pointSize: 12, weight: .regular)
        icon.contentTintColor = tint
        icon.setContentHuggingPriority(.required, for: .horizontal)
        let text = label(step.text, size: 12, weight: step.state == .current ? .medium : .regular,
                         color: step.state == .done ? .secondaryLabelColor : .labelColor)
        text.preferredMaxLayoutWidth = width - 22
        let row = NSStackView(views: [icon, text])
        row.orientation = .horizontal
        row.alignment = .firstBaseline
        row.spacing = 6
        return row
    }

    private func badge(_ state: IPhoneSetupGuide.State) -> NSView {
        let (text, color): (String, NSColor) = switch state {
        case .ready: (IPhoneSetupStrings.ready, .systemGreen)
        case .active: (IPhoneSetupStrings.active, .systemGreen)
        case .needsSetup: (IPhoneSetupStrings.needsSetup, .systemOrange)
        case .unavailable: (IPhoneSetupStrings.unavailable, .secondaryLabelColor)
        case .noPhone: (IPhoneSetupStrings.connectPhone, .secondaryLabelColor)
        }
        let field = label(text, size: 11, weight: .semibold, color: color)
        field.setContentHuggingPriority(.required, for: .horizontal)
        field.setContentCompressionResistancePriority(.required, for: .horizontal)
        field.setAccessibilityIdentifier("phone.setupGuide.state")
        return field
    }

    private func orDivider(width: CGFloat) -> NSView {
        let left = NSBox(), right = NSBox()
        left.boxType = .separator
        right.boxType = .separator
        let word = label(IPhoneSetupStrings.or.uppercased(with: .current), size: 10, weight: .semibold, color: .tertiaryLabelColor)
        word.setContentHuggingPriority(.required, for: .horizontal)
        let row = NSStackView(views: [left, word, right])
        row.orientation = .horizontal
        row.spacing = 8
        row.distribution = .fill
        left.widthAnchor.constraint(equalTo: right.widthAnchor).isActive = true
        return row
    }

    private func footer(_ guide: IPhoneSetupGuide, width: CGFloat) -> NSView {
        let way = guide.setting.pinned.flatMap { kind in IPhoneSetupGuide.Way(rawValue: kind.rawValue) }
        let line = label(way.map { IPhoneSetupStrings.chosenLine(IPhoneSetupStrings.name($0)) } ?? IPhoneSetupStrings.automaticLine,
                         size: 11, color: .secondaryLabelColor)
        line.preferredMaxLayoutWidth = width
        var buttons: [NSView] = []
        if way != nil {
            buttons.append(button(IPhoneSetupStrings.useAutomatic, primary: false, id: "use.auto") { [weak self] in self?.onUse(.auto) })
        }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        buttons.append(spacer)
        if guide.phoneName != nil {
            buttons.append(button(IPhoneSetupStrings.checkAgain, primary: false, id: "checkAgain") { [weak self] in self?.onCheckAgain() })
        }
        buttons.append(button(IPhoneSetupStrings.done, primary: true, id: "done") { [weak self] in self?.onDone() })
        let row = NSStackView(views: buttons)
        row.orientation = .horizontal
        row.spacing = 8
        let column = NSStackView(views: [line, row])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 10
        row.widthAnchor.constraint(equalToConstant: width).isActive = true
        return column
    }

    private func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = .systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.isSelectable = false
        return field
    }

    private func button(_ title: String, primary: Bool, id: String, _ action: @escaping () -> Void) -> NSView {
        let button = NSButton(title: title, target: self, action: #selector(pressed(_:)))
        button.bezelStyle = .push
        button.controlSize = .small
        if primary { button.keyEquivalent = id == "done" ? "\r" : "" }
        button.setAccessibilityIdentifier("phone.setupGuide.\(id)")
        buttonActions[ObjectIdentifier(button)] = action
        return button
    }

    @objc private func pressed(_ sender: NSButton) {
        buttonActions[ObjectIdentifier(sender)]?()
    }

    static func symbol(_ way: IPhoneSetupGuide.Way) -> String {
        switch way {
        case .mirroring: "rectangle.on.rectangle"
        case .bluetooth: "dot.radiowaves.left.and.right"
        case .xctest: "hammer"
        }
    }
}
