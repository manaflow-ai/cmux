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
    /// The popover's lists (cmux issue 78073): plain rows on the popover's own glass, as an `NSPopover`'s form
    /// lays out its controls, with no fill, rim or hairline of their own (the rounded cards read as a web
    /// page's). The rows keep their own padding, so their labels line up with the header's and the footer's.
    static let listInset: CGFloat = 0
    static let listHairlineInset: CGFloat = listInset + HomeChiefQuietRowView.horizontalPadding
    private var hairlines: [CALayer] = []
    /// A plain list (the popover's): no fill, rim or hairlines.
    let isList: Bool
    /// The rows' inset from the fill's sides.
    let rowInset: CGFloat
    /// The hairlines' inset from the fill's sides.
    let hairlineInset: CGFloat

    /// A form group; `list` is the popover's plain list: rows with no gap and no fill, rim or hairline.
    init(list: Bool = false) {
        isList = list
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

    /// How many hairlines show now (a plain list shows none).
    var shownHairlines: Int { hairlines.filter { !$0.isHidden }.count }

    /// Hides the group when it shows no row; true when one shows.
    @discardableResult
    func hideWhenEmpty() -> Bool {
        let shows = arrangedSubviews.contains { !$0.isHidden }
        isHidden = !shows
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
        let shown = isList ? [] : arrangedSubviews.filter { !$0.isHidden }
        let gaps = zip(shown, shown.dropFirst()).map { above, below in
            above.frame.midY < below.frame.midY ? (above.frame.maxY + below.frame.minY) / 2 : (above.frame.minY + below.frame.maxY) / 2
        }
        while hairlines.count < gaps.count {
            let line = CALayer()
            layer?.addSublayer(line)
            hairlines.append(line)
        }
        let thickness = 1 / (window?.backingScaleFactor ?? 2)
        let color = performWithTheme { Palette.separator.cgColor }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, line) in hairlines.enumerated() {
            line.isHidden = index >= gaps.count
            guard index < gaps.count else { continue }
            line.backgroundColor = color
            line.frame = CGRect(x: hairlineInset, y: (gaps[index] - thickness / 2).rounded(.down), width: bounds.width - 2 * hairlineInset,
                                height: thickness)
        }
        CATransaction.commit()
    }

    private func applyTheme() {
        performWithTheme {
            layer?.backgroundColor = isList ? nil : Palette.groupFill.cgColor
            layer?.borderColor = isList ? nil : Palette.groupStroke.cgColor
        }
        layer?.borderWidth = isList ? 0 : 1 / (window?.backingScaleFactor ?? 2)
        needsLayout = true
    }
}
