import AppKit
import CmuxNextActions
import CmuxNextDesign

/// The inline shortcut recorder over the palette's list: the action, its
/// current shortcut, the chord just pressed, why it cannot be saved or what
/// it collides with, and the choices with their keys. A small glass panel
/// like the Actions menu; rebuilt on each change (a handful of rows).
final class PaletteShortcutRecorderView: NSView {
    struct LayoutKey: Equatable {
        let width: CGFloat
        let height: CGFloat
        let cornerRadius: CGFloat
        let horizontalPadding: CGFloat
        let space2: CGFloat
        let space4: CGFloat
        let firstHeaderRowHeight: CGFloat
        let rowHeight: CGFloat
        let keycapSize: CGFloat
        let listInset: CGFloat
        let actionsMenuRowHeight: CGFloat
        let messageHeight: CGFloat
        let actionTitle: String
        let currentHidden: Bool
        let currentKeycaps: [String]
        let recordedHidden: Bool
        let recordedKeycaps: [String]
        let message: String
        let messageFont: NSFont?
        let rowCount: Int
        let scale: CGFloat
    }

    var onChoose: ((PaletteShortcutOption) -> Void)?

    /// The panel's material: glass, or opaque under Reduce Transparency.
    let glass = Glass.makeOverlayPanel(cornerRadius: PaletteLayout.actionsMenuCornerRadius, tone: .neutralGlass(.transient))
    private let content = FlippedView()
    private let title = PaletteText.label(Typography.header, tone: .secondary)
    private let action = PaletteText.label(Typography.bodyEmphasized)
    private let current = PaletteKeycapsView()
    private let noneLabel = PaletteText.label(Typography.caption, tone: .tertiary)
    private let recorded = PaletteKeycapsView()
    private let message = ChromeLabel(wrappingLabelWithString: "")
    private var rowViews: [PaletteMenuRow] = []
    private(set) var cachedLayoutKey: LayoutKey?

    override init(frame: NSRect) {
        super.init(frame: frame)
        glass.translatesAutoresizingMaskIntoConstraints = true
        glass.contentView.addSubview(content)
        message.font = Typography.body
        message.maximumNumberOfLines = 4
        title.stringValue = PaletteStrings.recorderTitle
        noneLabel.stringValue = PaletteStrings.noShortcut
        [title, action, current, noneLabel, recorded, message].forEach(content.addSubview)
        addSubview(glass)
        setAccessibilityIdentifier("cmux.commandPalette.shortcutRecorder")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        cachedLayoutKey = nil
        needsLayout = true
    }

    private func applyColors() {
        performWithTheme {
            glass.applyTheme()
            let secondary = Palette.textSecondary
            if message.textColor != secondary { message.textColor = secondary }
        }
    }

    static var messageHeight: CGFloat { Typography.body.pointSize * 1.3 * 3 }

    /// Height the panel wants for `state`.
    static func height(for state: PaletteShortcutRecorderState) -> CGFloat {
        Metrics.space4 + PaletteLayout.firstHeaderRowHeight + PaletteLayout.rowHeight + PaletteLayout.keycapSize + Metrics.space4
            + messageHeight + Metrics.space2 + CGFloat(state.options.count) * PaletteLayout.actionsMenuRowHeight + PaletteLayout.listInset
    }

    func update(_ state: PaletteShortcutRecorderState) {
        if action.stringValue != state.actionTitle { action.stringValue = state.actionTitle }
        let nextCurrent = state.currentKeycaps ?? []
        if current.keycaps != nextCurrent { current.keycaps = nextCurrent }
        let nextCurrentHidden = state.currentKeycaps == nil
        if current.isHidden != nextCurrentHidden { current.isHidden = nextCurrentHidden }
        if noneLabel.isHidden != !nextCurrentHidden { noneLabel.isHidden = !nextCurrentHidden }
        let nextRecorded = state.recorded?.keycaps ?? []
        if recorded.keycaps != nextRecorded { recorded.keycaps = nextRecorded }
        let nextRecordedHidden = state.recorded == nil
        if recorded.isHidden != nextRecordedHidden { recorded.isHidden = nextRecordedHidden }
        let bodyFont = Typography.body
        if message.font != bodyFont { message.font = bodyFont }
        let nextMessage = state.message ?? ""
        if message.stringValue != nextMessage { message.stringValue = nextMessage }
        rowViews.forEach { $0.removeFromSuperview() }
        let options = state.options
        rowViews = options.enumerated().map { index, option in
            let row = PaletteMenuRow(command: Self.command(option), keycaps: Self.keycaps(option), isSelected: index == 0 && state.pending != nil)
            // Press, drag and release, as in the Actions menu: the release picks the option it ends on.
            row.onPress = { [weak self] event in
                guard let self else { return }
                PalettePress.track(event, in: self.content, row: { point in
                    self.rowViews.firstIndex { $0.frame.contains(point) }
                }, select: { _ in }, release: { index in
                    if options.indices.contains(index) { self.onChoose?(options[index]) }
                })
            }
            content.addSubview(row)
            return row
        }
        cachedLayoutKey = nil
        needsLayout = true
    }

    private static func command(_ option: PaletteShortcutOption) -> PaletteCommand {
        let (title, symbol): (String, String) = switch option {
        case .save: (PaletteStrings.optionSave, "checkmark")
        case .replace: (PaletteStrings.optionReplace, "arrow.triangle.swap")
        case .keepBoth: (PaletteStrings.optionKeepBoth, "square.on.square")
        case .cancel: (PaletteStrings.optionCancel, "xmark")
        case .remove: (PaletteStrings.optionRemove, "minus.circle")
        case .restoreDefault: (PaletteStrings.optionRestoreDefault, "arrow.counterclockwise")
        }
        return PaletteCommand(id: title, title: title, symbol: symbol, effect: .performKeepingOpen {})
    }

    private static func keycaps(_ option: PaletteShortcutOption) -> [String] {
        switch option {
        case .save, .replace: ["↩"]
        case .keepBoth: ["⌥", "↩"]
        case .cancel: ["⎋"]
        case .remove: ["⌫"]
        case .restoreDefault: ["⇧", "⌫"]
        }
    }

    override func layout() {
        super.layout()
        let cornerRadius = PaletteLayout.actionsMenuCornerRadius
        let padding = PaletteLayout.horizontalPadding
        let space2 = Metrics.space2
        let space4 = Metrics.space4
        let firstHeaderRowHeight = PaletteLayout.firstHeaderRowHeight
        let rowHeight = PaletteLayout.rowHeight
        let keycapSize = PaletteLayout.keycapSize
        let listInset = PaletteLayout.listInset
        let actionsMenuRowHeight = PaletteLayout.actionsMenuRowHeight
        let messageHeight = Self.messageHeight
        let key = LayoutKey(
            width: bounds.width,
            height: bounds.height,
            cornerRadius: cornerRadius,
            horizontalPadding: padding,
            space2: space2,
            space4: space4,
            firstHeaderRowHeight: firstHeaderRowHeight,
            rowHeight: rowHeight,
            keycapSize: keycapSize,
            listInset: listInset,
            actionsMenuRowHeight: actionsMenuRowHeight,
            messageHeight: messageHeight,
            actionTitle: action.stringValue,
            currentHidden: current.isHidden,
            currentKeycaps: current.keycaps,
            recordedHidden: recorded.isHidden,
            recordedKeycaps: recorded.keycaps,
            message: message.stringValue,
            messageFont: message.font,
            rowCount: rowViews.count,
            scale: window?.backingScaleFactor ?? 2
        )
        guard cachedLayoutKey != key else { return }
        cachedLayoutKey = key
        if glass.frame != bounds { glass.frame = bounds }
        if glass.cornerRadius != cornerRadius { glass.cornerRadius = cornerRadius }
        let contentFrame = CGRect(origin: .zero, size: glass.bounds.size)
        if content.frame != contentFrame { content.frame = contentFrame }
        let width = bounds.width - 2 * padding
        var y = space4
        let titleFrame = content.pixelAligned(NSRect(x: padding, y: y, width: width, height: PaletteText.height(title)))
        if title.frame != titleFrame { title.frame = titleFrame }
        y += firstHeaderRowHeight
        let actionHeight = PaletteText.height(action)
        let currentSize = current.isHidden ? CGSize(width: PaletteText.fittingWidth(noneLabel), height: PaletteText.height(noneLabel))
            : current.intrinsicContentSize
        let right = bounds.width - padding - currentSize.width
        let actionFrame = content.pixelAligned(NSRect(x: padding, y: y + (rowHeight - actionHeight) / 2,
                                                      width: max(0, right - padding - space4), height: actionHeight))
        if action.frame != actionFrame { action.frame = actionFrame }
        let currentFrame = content.pixelAligned(NSRect(x: right, y: y + (rowHeight - currentSize.height) / 2,
                                                       width: currentSize.width, height: currentSize.height))
        if current.frame != currentFrame { current.frame = currentFrame }
        if noneLabel.frame != currentFrame { noneLabel.frame = currentFrame }
        y += rowHeight
        let recordedSize = recorded.intrinsicContentSize
        let recordedFrame = content.pixelAligned(NSRect(x: (bounds.width - recordedSize.width) / 2, y: y,
                                                        width: recordedSize.width, height: recordedSize.height))
        if recorded.frame != recordedFrame { recorded.frame = recordedFrame }
        y += keycapSize + space4
        if message.preferredMaxLayoutWidth != width { message.preferredMaxLayoutWidth = width }
        let messageFrame = content.pixelAligned(NSRect(x: padding, y: y, width: width, height: messageHeight))
        if message.frame != messageFrame { message.frame = messageFrame }
        y += messageHeight + space2
        for row in rowViews {
            let rowFrame = NSRect(x: listInset, y: y, width: bounds.width - 2 * listInset, height: actionsMenuRowHeight)
            if row.frame != rowFrame { row.frame = rowFrame }
            y += actionsMenuRowHeight
        }
    }
}
