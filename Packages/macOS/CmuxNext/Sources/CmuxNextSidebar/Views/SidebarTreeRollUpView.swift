import AppKit
import CmuxNextDesign
import QuartzCore

/// A row's roll-up on its title line: what under it may need the person. A folded tree parent's hidden
/// sessions (`sidebar.sessionTree`, lineage nesting) and a chat's failed subagents it lists no line for
/// (`WorkspaceRowContent.drawnRollUp`). Only two states draw, each a dot in its color and a count, in a
/// fixed order: waiting on you, failed. How many it hides, what runs and what finished unread draw nothing:
/// Leo 2026-11-23, on a row reading "⚠ [1] [•1]": "this is weird and bad and unncessary"; 05:09Z: "state can
/// only be relevant when you may need to investigate/take action." The row's own unread dot stays the
/// one unread mark. Hidden when nothing actionable is under the row; VoiceOver still names every count
/// (`Strings.rollUp`).
final class SidebarTreeRollUpView: NSView {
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

    private struct TintKey: Equatable {
        let dotColors: [ColorKey]
        let textColor: ColorKey
        let scale: CGFloat
    }

    private struct VisibleChipKey: Equatable {
        let index: Int
        let size: CGSize
    }

    private struct LayoutKey: Equatable {
        let size: CGSize
        let dotSide: CGFloat
        let space1: CGFloat
        let space2: CGFloat
        let visibleChips: [VisibleChipKey]
    }

    struct Chip {
        let state: SidebarAgentState
        let dot = CALayer()
        let count = SidebarRowView.label(font: SidebarStyle.badgeFont)
    }

    /// The states a person may need to act on; the others (idle, running, finished unread) draw nothing.
    static let drawnStates: [SidebarAgentState] = [.blocked, .failed]
    let chips = SidebarTreeRollUpView.drawnStates.map { Chip(state: $0) }
    private var cachedChipSizes: [(text: String, font: NSFont?, size: NSSize)?] = Array(
        repeating: nil,
        count: SidebarTreeRollUpView.drawnStates.count
    )
    private(set) var rollUp: SidebarTreeRollUp?
    private var hasConfigured = false
    private var appliedTintKey: TintKey?
    private var appliedLayoutKey: LayoutKey?
    var measureChipSize: @MainActor (ChromeLabel) -> NSSize = { $0.intrinsicContentSize }
    var onConfigureWrite: (@MainActor () -> Void)?
    var onTint: (@MainActor () -> Void)?
    var onLayoutPass: (@MainActor () -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        let disabledActions: [String: any CAAction] = [
            "bounds": NSNull(), "position": NSNull(), "cornerRadius": NSNull(),
            "backgroundColor": NSNull(), "hidden": NSNull(),
        ]
        for chip in chips {
            chip.dot.actions = disabledActions
            layer?.addSublayer(chip.dot)
            addSubview(chip.count)
        }
        setAccessibilityElement(false) // the row's label says it (`Strings.rollUp`)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ rollUp: SidebarTreeRollUp?) {
        if hasConfigured, self.rollUp == rollUp {
            if !isHidden { tint() }
            return
        }
        hasConfigured = true
        self.rollUp = rollUp
        var any = false
        for (index, chip) in chips.enumerated() {
            let n = rollUp.map { Self.count(chip.state, in: $0) } ?? 0
            let nextText = n > 0 ? String(n) : ""
            if chip.count.stringValue != nextText {
                chip.count.setString(nextText)
                cachedChipSizes[index] = nil
            }
            let hidden = n == 0
            if chip.count.isHidden != hidden { chip.count.isHidden = hidden }
            if chip.dot.isHidden != hidden { chip.dot.isHidden = hidden }
            any = any || n > 0
        }
        appliedLayoutKey = nil
        if isHidden != !any { isHidden = !any }
        onConfigureWrite?()
        guard any else { return }
        tint()
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    static func count(_ state: SidebarAgentState, in rollUp: SidebarTreeRollUp) -> Int {
        switch state {
        case .blocked: rollUp.blocked
        case .failed: rollUp.failed
        case .running: rollUp.running
        case .finishedUnread: rollUp.unread
        case .idle: rollUp.total
        }
    }

    /// Waiting on you in the theme's attention color, failed in its danger color.
    static func color(_ state: SidebarAgentState) -> NSColor { // theme-scoped
        switch state {
        case .blocked: Palette.statusAttention
        case .failed: Palette.danger
        case .running, .idle: Palette.textSecondary
        case .finishedUnread: Palette.highlight
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if !isHidden { tint() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if !isHidden { tint() }
    }

    func tint() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let dotColors = chips.map { Self.color($0.state) }
            let textColor = Palette.textSecondary
            let dotKeys = dotColors.compactMap(ColorKey.init)
            let key: TintKey?
            if dotKeys.count == dotColors.count, let textKey = ColorKey(textColor) {
                key = TintKey(dotColors: dotKeys, textColor: textKey, scale: scale)
            } else {
                key = nil
            }
            if let key, appliedTintKey == key { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for (chip, dotColor) in zip(chips, dotColors) {
                chip.dot.backgroundColor = dotColor.cgColor
                chip.count.setColor(textColor)
            }
            CATransaction.commit()
            appliedTintKey = key
            onTint?()
        }
    }

    private static var dotSide: CGFloat { max(4, SidebarStyle.dotSize - 1) }

    private func resolvedChipSize(at index: Int) -> NSSize {
        let label = chips[index].count
        let text = label.stringValue
        let font = label.font
        if let cached = cachedChipSizes[index], cached.text == text, cached.font == font {
            return cached.size
        }
        let size = measureChipSize(label)
        cachedChipSizes[index] = (text, font, size)
        return size
    }

    /// A drawn chip's width: its dot, a gap, its count.
    private func width(at index: Int) -> CGFloat {
        chips[index].count.isHidden ? 0 : ceil(Self.dotSide + Metrics.space1 + resolvedChipSize(at: index).width)
    }

    override var intrinsicContentSize: NSSize {
        let shownIndices = chips.indices.filter { !chips[$0].count.isHidden }
        let widths = shownIndices.map(width(at:)).reduce(0, +) + CGFloat(max(0, shownIndices.count - 1)) * Metrics.space2
        return NSSize(width: widths, height: ceil(SidebarStyle.badgeFont.pointSize + Metrics.space2))
    }

    override func layout() {
        super.layout()
        let side = Self.dotSide
        let space1 = Metrics.space1
        let space2 = Metrics.space2
        var visibleChips: [VisibleChipKey] = []
        visibleChips.reserveCapacity(chips.count)
        for index in chips.indices where !chips[index].count.isHidden {
            visibleChips.append(VisibleChipKey(index: index, size: resolvedChipSize(at: index)))
        }
        let key = LayoutKey(size: bounds.size, dotSide: side, space1: space1, space2: space2, visibleChips: visibleChips)
        if appliedLayoutKey == key { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        var x: CGFloat = 0
        let h = bounds.height
        for entry in visibleChips {
            let chip = chips[entry.index]
            let text = entry.size
            let dotFrame = CGRect(x: x, y: (h - side) / 2, width: side, height: side)
            if chip.dot.frame != dotFrame { chip.dot.frame = dotFrame }
            if chip.dot.cornerRadius != side / 2 { chip.dot.cornerRadius = side / 2 }
            // The text box sits `space1` after the dot; the frame adds the label's padding around
            // it (a frame the size of the text alone clipped the digits).
            let countFrame = chip.count.frame(forAlignmentRect: NSRect(x: x + side + space1, y: (h - text.height) / 2,
                                                                       width: ceil(text.width), height: ceil(text.height)))
            if chip.count.frame != countFrame { chip.count.frame = countFrame }
            x += ceil(side + space1 + text.width) + space2
        }
        appliedLayoutKey = key
        onLayoutPass?()
    }
}
