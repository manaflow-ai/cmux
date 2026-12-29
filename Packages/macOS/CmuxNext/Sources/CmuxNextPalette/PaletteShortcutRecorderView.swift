import AppKit
import CmuxNextActions
import CmuxNextDesign

/// The inline shortcut recorder over the palette's list: the action, its
/// current shortcut, the chord just pressed, why it cannot be saved or what
/// it collides with, and the choices with their keys. A small glass panel
/// like the Actions menu; rebuilt on each change (a handful of rows).
final class PaletteShortcutRecorderView: NSView {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init?(_ color: NSColor) {
            guard let resolved = color.usingColorSpace(.extendedSRGB) else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct ThemeKey: Equatable {
        let secondary: ColorKey
        let glassTint: ColorKey
        let separator: ColorKey
        let windowBackground: ColorKey
        let opaqueLift: Double
        let material: OverlayMaterial
        let scale: CGFloat
    }

    private struct RowSpec: Equatable {
        let options: [PaletteShortcutOption]
        let selectsFirst: Bool
    }

    struct LayoutKey: Equatable {
        let width: CGFloat, height: CGFloat, cornerRadius: CGFloat
        let padding: CGFloat, space2: CGFloat, space4: CGFloat
        let firstHeaderRowHeight: CGFloat, rowHeight: CGFloat, keycapSize: CGFloat
        let listInset: CGFloat, actionsMenuRowHeight: CGFloat, messageHeight: CGFloat
        let title: String, action: String, none: String, currentHidden: Bool
        let currentKeycaps: [String], recordedHidden: Bool, recordedKeycaps: [String]
        let message: String, rowCount: Int, scale: CGFloat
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
    private var appliedState: PaletteShortcutRecorderState?
    private var appliedRowSpec: RowSpec?
    private var appliedThemeKey: ThemeKey?
    private(set) var cachedLayoutKey: LayoutKey?
    private var cachedTitleHeight: (text: String, font: NSFont?, height: CGFloat)?
    private var cachedActionHeight: (text: String, font: NSFont?, height: CGFloat)?
    private var cachedNoneSize: (text: String, font: NSFont?, size: CGSize)?
    var measureLabelHeight: @MainActor (NSTextField) -> CGFloat = { PaletteText.height($0) }
    var measureLabelSize: @MainActor (NSTextField) -> CGSize = { CGSize(width: PaletteText.fittingWidth($0), height: PaletteText.height($0)) }
    var onUpdateState: (@MainActor () -> Void)?
    var onRebuildRows: (@MainActor () -> Void)?
    var onApplyColors: (@MainActor () -> Void)?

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

    private func applyColors() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let secondary = Palette.textSecondary
            let glassTint = Palette.glassTint
            let separator = Palette.separator
            let windowBackground = Palette.windowBackground
            let opaqueLift = ChromeTunables.opaqueOverlayLift.value
            let material = glass.material
            let key: ThemeKey?
            if let secondaryKey = ColorKey(secondary),
               let tintKey = ColorKey(glassTint),
               let separatorKey = ColorKey(separator),
               let bgKey = ColorKey(windowBackground) {
                key = ThemeKey(secondary: secondaryKey, glassTint: tintKey, separator: separatorKey,
                               windowBackground: bgKey, opaqueLift: opaqueLift, material: material, scale: scale)
            } else {
                key = nil
            }
            if let key, appliedThemeKey == key { return }
            glass.applyTheme()
            message.textColor = secondary
            appliedThemeKey = key
            onApplyColors?()
        }
    }

    static var messageHeight: CGFloat { Typography.body.pointSize * 1.3 * 3 }

    /// Height the panel wants for `state`.
    static func height(for state: PaletteShortcutRecorderState) -> CGFloat {
        Metrics.space4 + PaletteLayout.firstHeaderRowHeight + PaletteLayout.rowHeight + PaletteLayout.keycapSize + Metrics.space4
            + messageHeight + Metrics.space2 + CGFloat(state.options.count) * PaletteLayout.actionsMenuRowHeight + PaletteLayout.listInset
    }

    func update(_ state: PaletteShortcutRecorderState) {
        let bodyFont = Typography.body
        if appliedState == state, message.font == bodyFont { return }
        appliedState = state
        if action.stringValue != state.actionTitle {
            action.stringValue = state.actionTitle
            cachedActionHeight = nil
        }
        let nextCurrent = state.currentKeycaps ?? []
        if current.keycaps != nextCurrent { current.keycaps = nextCurrent }
        let currentHidden = state.currentKeycaps == nil
        if current.isHidden != currentHidden { current.isHidden = currentHidden }
        if noneLabel.isHidden != !currentHidden { noneLabel.isHidden = !currentHidden }
        let nextRecorded = state.recorded?.keycaps ?? []
        if recorded.keycaps != nextRecorded { recorded.keycaps = nextRecorded }
        let recordedHidden = state.recorded == nil
        if recorded.isHidden != recordedHidden { recorded.isHidden = recordedHidden }
        if message.font != bodyFont { message.font = bodyFont }
        let nextMessage = state.message ?? ""
        if message.stringValue != nextMessage { message.stringValue = nextMessage }
        let options = state.options
        let rowSpec = RowSpec(options: options, selectsFirst: state.pending != nil)
        if appliedRowSpec != rowSpec {
            rowViews.forEach { $0.removeFromSuperview() }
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
            appliedRowSpec = rowSpec
            onRebuildRows?()
        }
        onUpdateState?()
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

    private func resolvedTitleHeight() -> CGFloat {
        let text = title.stringValue
        let font = title.font
        if let cached = cachedTitleHeight, cached.text == text, cached.font == font { return cached.height }
        let height = measureLabelHeight(title)
        cachedTitleHeight = (text, font, height)
        return height
    }

    private func resolvedActionHeight() -> CGFloat {
        let text = action.stringValue
        let font = action.font
        if let cached = cachedActionHeight, cached.text == text, cached.font == font { return cached.height }
        let height = measureLabelHeight(action)
        cachedActionHeight = (text, font, height)
        return height
    }

    private func resolvedNoneSize() -> CGSize {
        let text = noneLabel.stringValue
        let font = noneLabel.font
        if let cached = cachedNoneSize, cached.text == text, cached.font == font { return cached.size }
        let size = measureLabelSize(noneLabel)
        cachedNoneSize = (text, font, size)
        return size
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
            width: bounds.width, height: bounds.height, cornerRadius: cornerRadius,
            padding: padding, space2: space2, space4: space4,
            firstHeaderRowHeight: firstHeaderRowHeight, rowHeight: rowHeight, keycapSize: keycapSize,
            listInset: listInset, actionsMenuRowHeight: actionsMenuRowHeight, messageHeight: messageHeight,
            title: title.stringValue, action: action.stringValue, none: noneLabel.stringValue,
            currentHidden: current.isHidden, currentKeycaps: current.keycaps,
            recordedHidden: recorded.isHidden, recordedKeycaps: recorded.keycaps,
            message: message.stringValue, rowCount: rowViews.count, scale: window?.backingScaleFactor ?? 2
        )
        guard cachedLayoutKey != key else { return }
        cachedLayoutKey = key
        if glass.frame != bounds { glass.frame = bounds }
        if glass.cornerRadius != cornerRadius { glass.cornerRadius = cornerRadius }
        let contentFrame = CGRect(origin: .zero, size: glass.bounds.size)
        if content.frame != contentFrame { content.frame = contentFrame }
        let width = bounds.width - 2 * padding
        var y = Metrics.space4
        let nextTitleFrame = content.pixelAligned(NSRect(x: padding, y: y, width: width, height: resolvedTitleHeight()))
        if title.frame != nextTitleFrame { title.frame = nextTitleFrame }
        y += PaletteLayout.firstHeaderRowHeight
        let actionHeight = resolvedActionHeight()
        let currentSize = current.isHidden ? resolvedNoneSize() : current.intrinsicContentSize
        let right = bounds.width - padding - currentSize.width
        let nextActionFrame = content.pixelAligned(NSRect(x: padding, y: y + (PaletteLayout.rowHeight - actionHeight) / 2,
                                                          width: max(0, right - padding - Metrics.space4), height: actionHeight))
        if action.frame != nextActionFrame { action.frame = nextActionFrame }
        let currentFrame = content.pixelAligned(NSRect(x: right, y: y + (PaletteLayout.rowHeight - currentSize.height) / 2,
                                                       width: currentSize.width, height: currentSize.height))
        if current.frame != currentFrame { current.frame = currentFrame }
        if noneLabel.frame != currentFrame { noneLabel.frame = currentFrame }
        y += PaletteLayout.rowHeight
        let recordedSize = recorded.intrinsicContentSize
        let nextRecordedFrame = content.pixelAligned(NSRect(x: (bounds.width - recordedSize.width) / 2, y: y,
                                                            width: recordedSize.width, height: recordedSize.height))
        if recorded.frame != nextRecordedFrame { recorded.frame = nextRecordedFrame }
        y += PaletteLayout.keycapSize + Metrics.space4
        if message.preferredMaxLayoutWidth != width { message.preferredMaxLayoutWidth = width }
        let nextMessageFrame = content.pixelAligned(NSRect(x: padding, y: y, width: width, height: Self.messageHeight))
        if message.frame != nextMessageFrame { message.frame = nextMessageFrame }
        y += Self.messageHeight + Metrics.space2
        let rowInset = PaletteLayout.listInset
        for row in rowViews {
            let nextRowFrame = NSRect(x: rowInset, y: y, width: bounds.width - 2 * rowInset, height: PaletteLayout.actionsMenuRowHeight)
            if row.frame != nextRowFrame { row.frame = nextRowFrame }
            y += PaletteLayout.actionsMenuRowHeight
        }
    }
}
