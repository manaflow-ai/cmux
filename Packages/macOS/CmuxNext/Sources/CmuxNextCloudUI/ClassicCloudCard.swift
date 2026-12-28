import AppKit
import CmuxNextDaemonService
import CmuxNextDesign

/// A dialog of the Cloud v1 pane: a title, rows of a label and its control, a line of notes and its buttons, centered over
/// the window. It keeps one size while it shows. A subclass fills ``stack`` and ``finish(accept:extra:)`` closes it.
class ClassicCloudCard: NSView {
    static let width: CGFloat = 480
    /// The labels' column: at least and at most this wide.
    static let labelWidth: ClosedRange<CGFloat> = 76...150
    static var inner: CGFloat { width - Metrics.space5 * 2 }

    let stack = NSStackView()
    /// The rows' labels, which share one column as wide as the longest of them.
    private var names: [NSView] = []
    private let cardWidth: CGFloat
    private(set) var acceptButton: CmuxDialogButtonView?
    private var end: ((Bool) -> Void)?

    init(title: String, identifier: String, cardWidth: CGFloat = ClassicCloudCard.width) {
        self.cardWidth = cardWidth
        super.init(frame: .zero)
        let padding = Metrics.space5
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = Metrics.space4
        stack.edgeInsets = NSEdgeInsets(top: padding, left: padding, bottom: padding, right: padding)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.widthAnchor.constraint(equalToConstant: cardWidth).isActive = true
        stack.addArrangedSubview(Self.label(title, font: Typography.system(size: TypeScale.title, weight: TypeScale.emphasis)))
        self.identifier = NSUserInterfaceItemIdentifier(identifier)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilitySubrole(.dialog)
        setAccessibilityLabel(title)
        setAccessibilityModal(true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // MARK: Parts

    static func label(_ text: String, font: NSFont = Typography.body, ink: ThemeInk = .primary, lines: Int = 1) -> ThemedLabel {
        let label = lines == 1 ? ThemedLabel(labelWithString: text) : ThemedLabel(wrappingLabelWithString: text)
        label.font = font
        label.ink = ink
        label.maximumNumberOfLines = lines
        label.lineBreakMode = lines == 1 ? .byTruncatingTail : .byWordWrapping
        label.preferredMaxLayoutWidth = inner
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    static func popup(_ label: String, identifier: String, target: AnyObject? = nil, action: Selector? = nil) -> ThemedPopUpButton {
        let popup = ThemedPopUpButton(frame: .zero, pullsDown: false)
        popup.autoenablesItems = false
        popup.target = target
        popup.action = action
        popup.setAccessibilityLabel(label)
        popup.identifier = NSUserInterfaceItemIdentifier(identifier)
        popup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return popup
    }

    static func field(_ placeholder: String, label: String, identifier: String) -> ThemedTextField {
        let field = ThemedTextField(string: "")
        field.font = Typography.body
        field.placeholderString = placeholder
        field.setAccessibilityLabel(label)
        field.identifier = NSUserInterfaceItemIdentifier(identifier)
        return field
    }

    static func box(_ field: NSTextField, width: CGFloat? = nil) -> ThemedFieldBox {
        let box = ThemedFieldBox(field: field, height: 24 * Typography.userScale)
        box.setContentHuggingPriority(.defaultLow, for: .horizontal)
        if let width { box.widthAnchor.constraint(equalToConstant: width).isActive = true }
        return box
    }

    /// A row: its label and optional help in a shared column, then its controls. `fills`: the first control takes the rest.
    func addRow(_ label: String, _ controls: [NSView], fills: Bool = false, help: NSView? = nil) {
        let name = Self.label(label, ink: .secondary)
        name.alignment = .right
        let caption = NSStackView(views: (help.map { [$0] } ?? []) + [NSView(), name])
        caption.alignment = .centerY
        caption.spacing = Metrics.space1
        names.append(caption)
        let row = NSStackView(views: [caption] + controls + (fills ? [] : [NSView()]))
        row.spacing = Metrics.space3
        row.alignment = .centerY
        add(row)
    }

    /// Adds `view` across the card.
    func add(_ view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalToConstant: cardWidth - stack.edgeInsets.left - stack.edgeInsets.right).isActive = true
    }

    /// The last row, and the glass around it all: `leading`, then Cancel and the button that accepts.
    func finish(accept: String, cancel: String = CloudStrings.cancel, leading: [NSView] = []) {
        let cancel = CmuxDialogButtonView(standalone: CmuxDialogButton(id: "cancel", title: cancel, role: .cancel), target: self, action: #selector(cancelPressed))
        let accept = CmuxDialogButtonView(standalone: CmuxDialogButton(id: "accept", title: accept, role: .default), target: self, action: #selector(acceptPressed))
        acceptButton = accept
        for button in [cancel, accept] {
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        let row = NSStackView(views: leading + [NSView(), cancel, accept])
        row.spacing = Metrics.space3
        row.alignment = .centerY
        add(row)

        let widest = names.map { ceil($0.fittingSize.width) }.max() ?? 0
        let column = min(max(widest, Self.labelWidth.lowerBound), Self.labelWidth.upperBound)
        for name in names { name.widthAnchor.constraint(equalToConstant: column).isActive = true }

        let size = stack.fittingSize
        let holder = NSView(frame: NSRect(origin: .zero, size: size))
        holder.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: holder.leadingAnchor), stack.trailingAnchor.constraint(equalTo: holder.trailingAnchor),
            stack.topAnchor.constraint(equalTo: holder.topAnchor), stack.bottomAnchor.constraint(equalTo: holder.bottomAnchor),
        ])
        let surface = CmuxDialogCardSurface(content: holder, cornerRadius: Metrics.buttonContainer(padding: Metrics.space5).outerRadius)
        surface.translatesAutoresizingMaskIntoConstraints = true
        surface.frame = NSRect(origin: .zero, size: size)
        surface.autoresizingMask = [.width, .height]
        // Sized first: a surface added before would grow by the whole size again.
        setFrameSize(size)
        addSubview(surface)
    }

    // MARK: Showing

    /// The field that takes the keyboard.
    var firstField: NSView? { nil }

    /// Shows the card over `window` until it is accepted (true) or closed any other way.
    func ask(over window: NSWindow) async -> Bool {
        let handle = WindowOverlayHost.host(for: window).present(self, options: .dialog())
        if let firstField { FocusRoute(.person, "the person opened a Cloud v1 dialog: type its first field").moveKeyboard(in: self.window, to: firstField) }
        return await withCheckedContinuation { answer in
            var accepted = false
            end = { [weak handle] accepts in
                accepted = accepts
                handle?.dismiss()
            }
            handle.onDismiss = { [weak self] in
                self?.didClose()
                answer.resume(returning: accepted)
            }
        }
    }

    /// Whether the card closes on its accepting button; one with a problem to show answers false.
    func accepts() -> Bool { true }

    /// The card left, however it was closed: work that only served it ends here.
    func didClose() {}

    /// Closes the card as Cancel does.
    func close() { end?(false) }

    /// An info circle: its text shows under the pointer, and a press opens the page that says more.
    func info(_ title: String, _ text: String, page: String, open: @escaping (URL) -> Void) -> NSView {
        let button = ClassicCloudPressButton(label: title, image: .icon(symbol: "info.circle", size: 13))
        button.themedToolTip = text
        button.setAccessibilityHelp(text)
        button.onPress = { URL(string: page).map(open) }
        NSLayoutConstraint.activate([button.widthAnchor.constraint(equalToConstant: 20), button.heightAnchor.constraint(equalToConstant: 20)])
        return button
    }

    @objc private func acceptPressed() { if accepts() { end?(true) } }
    @objc private func cancelPressed() { end?(false) }
    override func cancelOperation(_ sender: Any?) { end?(false) }
}
