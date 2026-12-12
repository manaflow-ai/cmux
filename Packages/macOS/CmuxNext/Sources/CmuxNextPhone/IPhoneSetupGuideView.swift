public import AppKit

/// Draws an ``IPhoneSetupGuide``: a title, a line saying what this does, one numbered checklist (done steps checked,
/// one current step highlighted with its buttons, later steps dimmed), and when every step is done a Try It card;
/// Check Again and Done at the bottom. No state of its own:
/// ``show(_:)`` redraws from the model.
@MainActor
public final class IPhoneSetupGuideView: NSView {
    public static let width: CGFloat = 440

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
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 22, left: 22, bottom: 18, right: 22)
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
        let inner = Self.width - 44
        let header = NSStackView(views: [symbol("dot.radiowaves.left.and.right", size: 22, tint: .controlAccentColor),
                                         label(IPhoneSetupStrings.title, size: 17, weight: .bold, width: inner - 40)])
        header.orientation = .horizontal
        header.spacing = 10
        add(header, width: inner)
        add(phoneLine(guide, width: inner), width: inner)
        add(label(IPhoneSetupStrings.intro, size: 12, color: .secondaryLabelColor, width: inner), width: inner)
        if let notice { add(label(notice, size: 12, color: .systemOrange, width: inner), width: inner) }
        switch guide.overall {
        case .unavailable(let why): add(unavailableCard(why, width: inner), width: inner)
        case .ready, .settingUp, .noPhone, .looking: break
        }
        let list = NSStackView()
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 0
        list.wantsLayer = true
        list.layer?.cornerRadius = 10
        list.layer?.cornerCurve = .continuous
        list.layer?.borderWidth = 1
        list.layer?.borderColor = NSColor.separatorColor.cgColor
        list.layer?.backgroundColor = NSColor.quaternaryLabelColor.withAlphaComponent(0.06).cgColor
        for (index, step) in guide.steps.enumerated() {
            if index > 0 {
                let line = NSBox()
                line.boxType = .separator
                list.addArrangedSubview(line)
                line.widthAnchor.constraint(equalToConstant: inner).isActive = true
            }
            let row = stepRow(step, number: index + 1, macName: guide.macName, width: inner)
            list.addArrangedSubview(row)
            row.widthAnchor.constraint(equalToConstant: inner).isActive = true
        }
        add(list, width: inner)
        if guide.overall == .ready { add(readyCard(width: inner), width: inner) }
        if let other = guide.otherDriver {
            add(label(IPhoneSetupStrings.otherDriver(IPhoneSetupStrings.driverName(other)), size: 11, color: .secondaryLabelColor, width: inner),
                width: inner)
        }
        add(footer(guide, width: inner), width: inner)
        add(label(IPhoneSetupStrings.simulatorFootnote, size: 11, color: .tertiaryLabelColor, width: inner), width: inner)
    }

    private func add(_ view: NSView, width: CGFloat) {
        stack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalToConstant: width).isActive = true
    }

    // MARK: pieces

    private func phoneLine(_ guide: IPhoneSetupGuide, width: CGFloat) -> NSView {
        let text: String
        let symbolName: String
        let tint: NSColor
        switch (guide.phoneName, guide.overall) {
        case (let name?, _): (text, symbolName, tint) = (IPhoneSetupStrings.forPhone(name), "iphone", .labelColor)
        case (nil, .looking): (text, symbolName, tint) = (IPhoneSetupStrings.looking, "iphone", .secondaryLabelColor)
        default: (text, symbolName, tint) = (IPhoneSetupStrings.noPhone, "iphone.slash", .secondaryLabelColor)
        }
        let row = NSStackView(views: [symbol(symbolName, size: 13, tint: tint),
                                      label(text, size: 13, weight: .semibold, color: tint, width: width - 24)])
        row.orientation = .horizontal
        row.spacing = 6
        row.setAccessibilityIdentifier("phone.setupGuide.phone")
        return row
    }

    private func stepRow(_ step: IPhoneSetupGuide.Step, number: Int, macName: String, width: CGFloat) -> NSView {
        let mark: NSView
        switch step.state {
        case .done: mark = symbol("checkmark.circle.fill", size: 16, tint: .systemGreen)
        case .current: mark = numberBadge(number, filled: true)
        case .todo: mark = numberBadge(number, filled: false)
        }
        mark.setAccessibilityIdentifier("phone.setupGuide.step.\(step.id.rawValue).\(step.state)")
        // VoiceOver hears the step's state with its title (the mark is only a checkmark or a number).
        switch step.state {
        case .done: mark.setAccessibilityLabel(IPhoneSetupStrings.stepDone)
        case .current: mark.setAccessibilityLabel(IPhoneSetupStrings.stepNow)
        case .todo: mark.setAccessibilityElement(false)
        }
        let textWidth = width - 28 - 28
        let titleColor: NSColor = switch step.state {
        case .done: .secondaryLabelColor
        case .current: .labelColor
        case .todo: .tertiaryLabelColor
        }
        let title = label(IPhoneSetupStrings.title(step.id), size: 13, weight: step.state == .current ? .semibold : .regular,
                          color: titleColor, width: textWidth)
        let column = NSStackView(views: [title])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 4
        if step.state == .current {
            column.addArrangedSubview(label(IPhoneSetupStrings.detail(step.id, macName: macName), size: 11.5,
                                            color: .secondaryLabelColor, width: textWidth))
        }
        if let note = step.note {
            let color: NSColor = note == .macBluetoothOff || note == .noPointer ? .systemOrange : .labelColor
            let line = label(IPhoneSetupStrings.note(note), size: 11.5, weight: .medium, color: color, width: textWidth)
            line.setAccessibilityIdentifier("phone.setupGuide.note.\(note)")
            column.addArrangedSubview(line)
        }
        if !step.actions.isEmpty {
            let buttons = NSStackView(views: step.actions.enumerated().map { index, action in
                self.button(IPhoneSetupStrings.button(action), primary: index == 0, id: "step.\(action.rawValue)") { [weak self] in
                    self?.onStep(action)
                }
            })
            buttons.orientation = .horizontal
            buttons.spacing = 8
            column.setCustomSpacing(8, after: column.arrangedSubviews.last ?? title)
            column.addArrangedSubview(buttons)
        }
        let row = NSStackView(views: [mark, column])
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 10
        row.edgeInsets = NSEdgeInsets(top: 11, left: 14, bottom: 11, right: 14)
        if step.state == .current {
            row.wantsLayer = true
            row.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.08).cgColor
        }
        row.setAccessibilityIdentifier("phone.setupGuide.step.\(step.id.rawValue)")
        return row
    }

    /// The last state: every step done, what to try, and a button that shows the phone.
    private func readyCard(width: CGFloat) -> NSView {
        let card = card(symbol: "checkmark.seal.fill", tint: .systemGreen, title: IPhoneSetupStrings.readyTitle,
                        body: IPhoneSetupStrings.readyBody, width: width, id: "ready")
        guard let row = card as? NSStackView, let text = row.arrangedSubviews.last as? NSStackView else { return card }
        let show = button(IPhoneSetupStrings.button(.tryIt), primary: true, id: "step.tryIt") { [weak self] in self?.onStep(.tryIt) }
        text.setCustomSpacing(8, after: text.arrangedSubviews.last ?? show)
        text.addArrangedSubview(show)
        return card
    }

    private func unavailableCard(_ why: String, width: CGFloat) -> NSView {
        card(symbol: "exclamationmark.triangle.fill", tint: .systemOrange, title: IPhoneSetupStrings.unavailableTitle, body: why,
             width: width, id: "unavailable")
    }

    private func card(symbol name: String, tint: NSColor, title: String, body: String, width: CGFloat, id: String) -> NSView {
        let text = NSStackView(views: [label(title, size: 13, weight: .semibold, width: width - 60),
                                       label(body, size: 11.5, color: .secondaryLabelColor, width: width - 60)])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 3
        let row = NSStackView(views: [symbol(name, size: 18, tint: tint), text])
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 10
        row.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        row.wantsLayer = true
        row.layer?.cornerRadius = 10
        row.layer?.cornerCurve = .continuous
        row.layer?.backgroundColor = tint.withAlphaComponent(0.12).cgColor
        row.setAccessibilityIdentifier("phone.setupGuide.\(id)")
        return row
    }

    private func footer(_ guide: IPhoneSetupGuide, width: CGFloat) -> NSView {
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        var views: [NSView] = [spacer]
        views.append(button(IPhoneSetupStrings.checkAgain, primary: false, id: "checkAgain") { [weak self] in self?.onCheckAgain() })
        views.append(button(IPhoneSetupStrings.done, primary: false, id: "done") { [weak self] in self?.onDone() })
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.spacing = 8
        return row
    }

    private func numberBadge(_ number: Int, filled: Bool) -> NSView {
        let text = NSTextField(labelWithString: "\(number)")
        text.font = .monospacedDigitSystemFont(ofSize: 11, weight: .bold)
        text.textColor = filled ? .white : .secondaryLabelColor
        text.alignment = .center
        let badge = NSView()
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 9
        badge.layer?.backgroundColor = filled ? NSColor.controlAccentColor.cgColor : NSColor.clear.cgColor
        badge.layer?.borderWidth = filled ? 0 : 1.2
        badge.layer?.borderColor = NSColor.tertiaryLabelColor.cgColor
        text.translatesAutoresizingMaskIntoConstraints = false
        badge.addSubview(text)
        NSLayoutConstraint.activate([
            badge.widthAnchor.constraint(equalToConstant: 18), badge.heightAnchor.constraint(equalToConstant: 18),
            text.centerXAnchor.constraint(equalTo: badge.centerXAnchor), text.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
        ])
        return badge
    }

    private func symbol(_ name: String, size: CGFloat, tint: NSColor) -> NSImageView {
        let view = NSImageView(image: NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage())
        view.symbolConfiguration = .init(pointSize: size, weight: .medium)
        view.contentTintColor = tint
        view.setContentHuggingPriority(.required, for: .horizontal)
        return view
    }

    private func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor = .labelColor,
                       width: CGFloat) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = .systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.isSelectable = false
        field.preferredMaxLayoutWidth = width
        return field
    }

    private func button(_ title: String, primary: Bool, id: String, _ action: @escaping () -> Void) -> NSView {
        let button = NSButton(title: title, target: self, action: #selector(pressed(_:)))
        button.bezelStyle = .push
        button.controlSize = .regular
        if primary { button.bezelColor = .controlAccentColor; button.keyEquivalent = "\r" }
        button.setAccessibilityIdentifier("phone.setupGuide.\(id)")
        buttonActions[ObjectIdentifier(button)] = action
        return button
    }

    @objc private func pressed(_ sender: NSButton) {
        buttonActions[ObjectIdentifier(sender)]?()
    }
}
