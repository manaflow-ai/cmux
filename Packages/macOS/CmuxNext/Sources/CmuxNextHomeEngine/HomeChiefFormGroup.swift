import AppKit
import CmuxNextDesign

/// One group of the Chief profile's rows, drawn as macOS 26 draws an info panel's (Messages' and
/// Contacts' info, System Settings' forms; Lawrence 2026-11-23, "drastically improve these UIs"): the rows
/// on one rounded fill (edged by a hairline where text contrast keeps the fill faint, ``Palette/groupStroke``),
/// a hairline between two shown rows. The rows keep the card's two columns
/// (``HomeChiefSettingsView/row(_:_:fills:)``); a hidden row takes its hairline with it.
@MainActor
final class HomeChiefFormGroup: NSStackView {
    static let corner: CGFloat = 10
    /// The rows' inset from the fill's sides.
    static let padding: CGFloat = 10
    /// The space between two rows; the hairline runs through its middle.
    static let rowGap: CGFloat = 12
    /// The popover's cards (Messages' info panel): rows edge to edge with no gap, each row keeping its
    /// own padding, and the hairline starting at the rows' label column.
    static let listInset: CGFloat = 4
    static let listHairlineInset: CGFloat = listInset + HomeChiefQuietRowView.horizontalPadding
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
        let fill: ColorKey
        let stroke: ColorKey
        let separator: ColorKey
        let scale: CGFloat
        let borderWidth: CGFloat
    }

    private struct HairlineKey: Equatable {
        let gaps: [CGFloat]
        let width: CGFloat
        let thickness: CGFloat
        let color: ColorKey
    }

    private var hairlines: [CALayer] = []
    private var appliedThemeKey: ThemeKey?
    private var appliedHairlineKey: HairlineKey?
    var onApplyTheme: (@MainActor () -> Void)?
    var onPlaceHairlines: (@MainActor () -> Void)?
    /// The rows' inset from the fill's sides.
    let rowInset: CGFloat
    /// The hairlines' inset from the fill's sides.
    let hairlineInset: CGFloat

    /// A form group; `list` is the popover's card: rows with no gap, hairlines at the label column.
    init(list: Bool = false) {
        rowInset = list ? Self.listInset : Self.padding
        hairlineInset = list ? Self.listHairlineInset : Self.padding
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = list ? 0 : Self.rowGap
        let vertical: CGFloat = list ? 0 : 8
        edgeInsets = NSEdgeInsets(top: vertical, left: rowInset, bottom: vertical, right: rowInset)
        wantsLayer = true
        layer?.cornerRadius = Self.corner
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Adds `row` across the group, inside its padding.
    func add(_ row: NSView) {
        insert(row, at: arrangedSubviews.count)
    }

    /// Inserts `row` across the group at `index`, inside its padding.
    func insert(_ row: NSView, at index: Int) {
        row.translatesAutoresizingMaskIntoConstraints = false
        insertArrangedSubview(row, at: index)
        row.widthAnchor.constraint(equalTo: widthAnchor, constant: -2 * rowInset).isActive = true
    }

    /// Hides the group when it shows no row; true when one shows.
    @discardableResult
    func hideWhenEmpty() -> Bool {
        let shows = arrangedSubviews.contains { !$0.isHidden }
        if isHidden != !shows { isHidden = !shows }
        return shows
    }

    override func layout() {
        super.layout()
        placeHairlines()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTheme()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    /// A hairline in the middle of each gap between two shown rows, inset as the rows are.
    private func placeHairlines() {
        let shown = arrangedSubviews.filter { !$0.isHidden }
        let gaps = zip(shown, shown.dropFirst()).map { above, below in
            above.frame.midY < below.frame.midY ? (above.frame.maxY + below.frame.minY) / 2 : (above.frame.minY + below.frame.maxY) / 2
        }
        let thickness = 1 / (window?.backingScaleFactor ?? 2)
        performWithTheme {
            let sepColor = Palette.separator
            let key = ColorKey(sepColor).map {
                HairlineKey(gaps: gaps, width: bounds.width, thickness: thickness, color: $0)
            }
            if let key, appliedHairlineKey == key { return }
            let cgColor = sepColor.cgColor
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            while hairlines.count < gaps.count {
                let line = CALayer()
                line.actions = [
                    "bounds": NSNull(), "position": NSNull(), "frame": NSNull(),
                    "backgroundColor": NSNull(), "hidden": NSNull(), "onOrderIn": NSNull(), "onOrderOut": NSNull(),
                ]
                layer?.addSublayer(line)
                hairlines.append(line)
            }
            for (index, line) in hairlines.enumerated() {
                line.isHidden = index >= gaps.count
                guard index < gaps.count else { continue }
                line.backgroundColor = cgColor
                line.frame = CGRect(x: hairlineInset, y: (gaps[index] - thickness / 2).rounded(.down), width: bounds.width - 2 * hairlineInset,
                                    height: thickness)
            }
            CATransaction.commit()
            appliedHairlineKey = key
            onPlaceHairlines?()
        }
    }

    private func applyTheme() {
        let scale = window?.backingScaleFactor ?? 2
        let borderWidth = 1 / scale
        performWithTheme {
            let fill = Palette.groupFill
            let stroke = Palette.groupStroke
            let separator = Palette.separator
            let key: ThemeKey?
            if let fillKey = ColorKey(fill),
               let strokeKey = ColorKey(stroke),
               let separatorKey = ColorKey(separator) {
                key = ThemeKey(fill: fillKey, stroke: strokeKey, separator: separatorKey, scale: scale, borderWidth: borderWidth)
            } else {
                key = nil
            }
            if let key, appliedThemeKey == key { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.backgroundColor = fill.cgColor
            layer?.borderColor = stroke.cgColor
            if layer?.borderWidth != borderWidth { layer?.borderWidth = borderWidth }
            CATransaction.commit()
            appliedThemeKey = key
            needsLayout = true
            onApplyTheme?()
        }
    }
}
