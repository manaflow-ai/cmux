public import AppKit
import CmuxNextDesign

/// Connected Devices' content, the Mac twin of the iPhone's Connected Devices sheet
/// (cmux-next-ios `TerminalConnectedDevicesSheet`): the grid and why, every device showing the
/// terminal with the size it asks for and who sets it, this Mac's Terminal Size When Shared (the
/// four modes and, in Priority Order, the ranked devices), and Take over. AppKit on the menu glass;
/// the App writes the setting (`mobile.terminalSizing`, `mobile.terminalSizingOrder`), the one
/// state the iPhone's sheet writes too, through the daemon.
@MainActor
public final class TerminalConnectedDevicesView: NSView {
    private struct SymbolKey: Hashable {
        let name: String
        let accessibilityDescription: String?
    }

    /// One mode of Terminal Size When Shared: its `mobile.terminalSizing` value and title (the
    /// Settings window's, from the settings schema).
    public struct Mode: Equatable, Sendable {
        public var value: String
        public var title: String
        public init(value: String, title: String) {
            self.value = value
            self.title = title
        }
    }

    /// What the view shows.
    public struct Content: Equatable, Sendable {
        public var sharing: TerminalSizeSharing?
        public var modes: [Mode]
        /// This Mac's `mobile.terminalSizing`.
        public var mode: String
        /// This Mac's `mobile.terminalSizingOrder`.
        public var order: [String]
        /// The last write failed: the reason, shown under the modes.
        public var error: String?
        public init(sharing: TerminalSizeSharing?, modes: [Mode], mode: String, order: [String], error: String? = nil) {
            self.sharing = sharing
            self.modes = modes
            self.mode = mode
            self.order = order
            self.error = error
        }
    }

    /// The popover's width (the iPhone sheet's rows at the Mac's type scale).
    public static let width: CGFloat = 300

    /// A mode was picked: its value, and the order to store with it (Priority Order with no stored
    /// order ranks every device in sight at once), else nil.
    public var onSetMode: (@MainActor (String, [String]?) -> Void)?
    /// The priority order was rearranged.
    public var onSetOrder: (@MainActor ([String]) -> Void)?
    /// Take over, with ``TerminalSizeSharing/takeOverSetsLatest``.
    public var onTakeOver: (@MainActor (Bool) -> Void)?
    /// The content's height changed (the popover follows it).
    public var onResize: (@MainActor () -> Void)?

    public private(set) var content: Content?
    private let stack = NSStackView()
    private let strings = ModuleResourceBundle.terminal
    private static let symbolCacheLimit = 32
    private var cachedSymbols: [SymbolKey: NSImage] = [:]
    private var symbolOrder: [SymbolKey] = []
    private var symbolHead = 0
    private var cachedFittingHeight: (content: Content?, height: CGFloat)?
    var resolveSymbol: @MainActor (String, String?) -> NSImage? = {
        NSImage(systemSymbolName: $0, accessibilityDescription: $1)
    }
    var onMeasureFittingHeight: (@MainActor () -> Void)?

    public init() {
        super.init(frame: .zero)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            widthAnchor.constraint(equalToConstant: Self.width),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(strings.text("terminal.devices.title", defaultValue: "Connected Devices"))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Shows `content`; rebuilt only when it changed.
    public func show(_ content: Content) {
        guard content != self.content else { return }
        self.content = content
        cachedFittingHeight = nil
        rebuild(content)
        onResize?()
    }

    /// The height the content needs at ``width``.
    public func fittingHeight() -> CGFloat {
        if let cached = cachedFittingHeight, cached.content == content { return cached.height }
        layoutSubtreeIfNeeded()
        let measured = ceil(fittingSize.height)
        cachedFittingHeight = (content, measured)
        onMeasureFittingHeight?()
        return measured
    }

    private func symbolImage(named name: String, accessibilityDescription: String? = nil) -> NSImage {
        let key = SymbolKey(name: name, accessibilityDescription: accessibilityDescription)
        if let cached = cachedSymbols[key] { return cached }
        guard let image = resolveSymbol(name, accessibilityDescription) else { return NSImage() }
        while cachedSymbols.count >= Self.symbolCacheLimit, symbolHead < symbolOrder.count {
            cachedSymbols.removeValue(forKey: symbolOrder[symbolHead])
            symbolHead += 1
        }
        if symbolHead >= Self.symbolCacheLimit {
            symbolOrder.removeFirst(symbolHead)
            symbolHead = 0
        }
        cachedSymbols[key] = image
        symbolOrder.append(key)
        return image
    }

    // MARK: Building

    private func rebuild(_ content: Content) {
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() } // visible-only: the card holds a few rows, one per device (at most 32), all on screen
        add(label(strings.text("terminal.devices.title", defaultValue: "Connected Devices"),
                  size: TypeScale.body, weight: TypeScale.emphasis), after: 2)
        if let sharing = content.sharing {
            add(label(sharing.gridTitle, size: TypeScale.title, weight: TypeScale.emphasis, monospaced: true, identifier: "devices.grid"), after: 0)
            add(label(sharing.reasonText(), ink: .secondary, wraps: true, identifier: "devices.reason"), after: 10)
            add(header(strings.text("terminal.devices.connected", defaultValue: "Connected")))
            for device in sharing.devices { add(row(device, in: sharing)) }
            stack.setCustomSpacing(12, after: stack.arrangedSubviews.last ?? stack)
        } else {
            add(label(strings.text("terminal.devices.notShared", defaultValue: "No other device shows this terminal."),
                      ink: .secondary, wraps: true), after: 12)
        }
        add(header(strings.text("terminal.devices.sizeWhenShared", defaultValue: "Terminal Size When Shared")))
        for mode in content.modes { add(radio(mode, on: mode.value == content.mode)) }
        add(label(Self.explanation(content.mode, strings: strings), ink: .secondary, wraps: true,
                  identifier: "devices.explanation"), after: 8)
        if let error = content.error { add(label(error, ink: .danger, wraps: true, identifier: "devices.error")) }
        if content.mode == "priority" {
            add(header(strings.text("terminal.devices.priorityOrder", defaultValue: "Priority Order")))
            let tokens = (content.sharing ?? .empty).orderTokens(content.order)
            for (index, token) in tokens.enumerated() { add(orderRow(token, index: index, of: tokens, in: content.sharing ?? .empty)) }
        }
        if let sharing = content.sharing, sharing.anotherViewSetsSize {
            let title = strings.text("terminal.sizedFor.takeOver", defaultValue: "Take over")
            let button = NSButton(title: title, target: self, action: #selector(takeOver))
            button.bezelStyle = .push
            button.controlSize = .regular
            button.setAccessibilityIdentifier("devices.takeOver")
            stack.setCustomSpacing(12, after: stack.arrangedSubviews.last ?? stack)
            add(button)
        }
    }

    private func add(_ view: NSView, after spacing: CGFloat? = nil) {
        stack.addArrangedSubview(view)
        if view is NSTextField || view is NSStackView {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -(stack.edgeInsets.left + stack.edgeInsets.right)).isActive = true
        }
        if let spacing { stack.setCustomSpacing(spacing, after: view) }
    }

    private func label(_ text: String, ink: ThemeInk = .primary, size: CGFloat = TypeScale.detail,
                       weight: NSFont.Weight = TypeScale.regular, monospaced: Bool = false, wraps: Bool = false,
                       identifier: String? = nil) -> ThemedLabel {
        let label = wraps ? ThemedLabel(wrappingLabelWithString: text) : ThemedLabel(labelWithString: text)
        label.font = monospaced ? .monospacedDigitSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
        label.ink = ink
        label.lineBreakMode = wraps ? .byWordWrapping : .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if let identifier { label.setAccessibilityIdentifier(identifier) }
        return label
    }

    private func header(_ text: String) -> ThemedLabel {
        let header = label(text, ink: .secondary, size: TypeScale.caption, weight: TypeScale.emphasis)
        header.setAccessibilityRole(.staticText)
        return header
    }

    /// A device: its glyph, name and size, and "Sets size" when it does.
    private func row(_ device: TerminalSizeSharing.Device, in sharing: TerminalSizeSharing) -> NSStackView {
        let glyph = ThemedImageView(image: symbolImage(named: device.symbol))
        glyph.ink = .secondary
        glyph.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: TypeScale.body, weight: TypeScale.regular)
        glyph.widthAnchor.constraint(equalToConstant: 20).isActive = true
        let name = label(sharing.title(of: device))
        let size = label(sharing.detail(of: device), ink: .secondary, size: TypeScale.caption, monospaced: true)
        let text = NSStackView(views: [name, size])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        var views: [NSView] = [glyph, text]
        if device.setsSize {
            let sets = label(strings.text("terminal.devices.setsSize", defaultValue: "Sets size"), ink: .secondary, size: TypeScale.caption)
            sets.setContentCompressionResistancePriority(.required, for: .horizontal)
            sets.setContentHuggingPriority(.required, for: .horizontal)
            views.append(sets)
        }
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.setAccessibilityElement(true)
        row.setAccessibilityRole(.group)
        row.setAccessibilityLabel(([sharing.title(of: device), sharing.detail(of: device)]
            + (device.setsSize ? [strings.text("terminal.devices.setsSize", defaultValue: "Sets size")] : [])).joined(separator: ", "))
        row.setAccessibilityIdentifier("devices.row.\(device.id)")
        return row
    }

    private func radio(_ mode: Mode, on: Bool) -> NSButton {
        let button = NSButton(radioButtonWithTitle: mode.title, target: self, action: #selector(pickMode(_:)))
        button.state = on ? .on : .off
        button.identifier = NSUserInterfaceItemIdentifier(mode.value)
        button.setAccessibilityIdentifier("devices.mode.\(mode.value)")
        button.font = .systemFont(ofSize: TypeScale.detail)
        return button
    }

    /// A ranked device: its rank, glyph and name, and Move Up / Move Down.
    private func orderRow(_ token: String, index: Int, of tokens: [String], in sharing: TerminalSizeSharing) -> NSStackView {
        let shown = sharing.orderRow(token)
        let rank = label("\(index + 1)", ink: .secondary, monospaced: true)
        rank.widthAnchor.constraint(equalToConstant: 16).isActive = true
        let glyph = ThemedImageView(image: symbolImage(named: shown.symbol ?? TerminalSizedFor.genericSymbol))
        glyph.ink = .secondary
        glyph.widthAnchor.constraint(equalToConstant: 18).isActive = true
        let name = label(shown.title)
        let up = move(symbol: "chevron.up", title: strings.text("terminal.devices.moveUp", defaultValue: "Move Up"),
                      tag: index * 2, enabled: index > 0)
        let down = move(symbol: "chevron.down", title: strings.text("terminal.devices.moveDown", defaultValue: "Move Down"),
                        tag: index * 2 + 1, enabled: index < tokens.count - 1)
        let row = NSStackView(views: [rank, glyph, name, up, down])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.setAccessibilityIdentifier("devices.order.\(index + 1)")
        return row
    }

    private func move(symbol: String, title: String, tag: Int, enabled: Bool) -> NSButton {
        let button = NSButton(image: symbolImage(named: symbol, accessibilityDescription: title),
                              target: self, action: #selector(moveRow(_:)))
        button.bezelStyle = .accessoryBarAction
        button.controlSize = .small
        button.tag = tag
        button.isEnabled = enabled
        button.toolTip = title
        button.setContentHuggingPriority(.required, for: .horizontal)
        return button
    }

    // MARK: Actions

    @objc private func pickMode(_ sender: NSButton) {
        guard let content, let value = sender.identifier?.rawValue, value != content.mode else { return }
        // Entering Priority Order ranks every device in sight at once (the iPhone's rule).
        let order = value == "priority" && content.order.isEmpty ? (content.sharing ?? .empty).orderTokens([]) : nil
        onSetMode?(value, order)
    }

    @objc private func moveRow(_ sender: NSButton) {
        guard let content else { return }
        let tokens = (content.sharing ?? .empty).orderTokens(content.order)
        onSetOrder?(TerminalSizeSharing.moved(tokens, at: sender.tag / 2, by: sender.tag % 2 == 0 ? -1 : 1))
    }

    @objc private func takeOver() {
        guard let sharing = content?.sharing else { return }
        onTakeOver?(sharing.takeOverSetsLatest)
    }

    /// What a mode does, under the modes (the iPhone sheet's footers).
    static func explanation(_ mode: String, strings: ModuleResourceBundle = .terminal) -> String {
        switch mode {
        case "mac":
            strings.text("terminal.devices.explain.mac", defaultValue: "The Mac keeps its size. Phones scroll sideways or leave space below the terminal.")
        case "latest":
            strings.text("terminal.devices.explain.latest", defaultValue: "The device you typed on or tapped last sets the size.")
        case "priority":
            strings.text("terminal.devices.explain.priority", defaultValue: "The first device in this list that shows the terminal sets the size.")
        default:
            strings.text("terminal.devices.explain.smallest", defaultValue: "Every device showing the terminal sees all of it. A phone makes the Mac's pane smaller while it shows a full-screen app.")
        }
    }
}

extension TerminalSizeSharing {
    /// No size state: the order still ranks this Mac.
    static let empty = TerminalSizeSharing(grid: TerminalGridSize(columns: 0, rows: 0), reason: nil, mode: nil, devices: [])
}
