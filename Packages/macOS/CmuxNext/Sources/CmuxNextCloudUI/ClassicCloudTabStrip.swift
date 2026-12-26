import AppKit
import CmuxNextDesign

/// The tabs under a machine's workspaces, each with its count. As in classic, a narrow pane tightens them, then drops the
/// counts, before a title is cut.
final class ClassicCloudTabStrip: NSView {
    typealias Tab = ClassicCloudDetailsView.Tab

    /// How roomy the tabs are; the first that fits is used.
    private enum Density: CaseIterable {
        case regular, tight, titlesOnly, narrow
        var padding: CGFloat { switch self { case .regular: Metrics.space3; case .tight, .titlesOnly: 4; case .narrow: 3 } }
        var gap: CGFloat { self == .regular ? 2 : self == .narrow ? 0 : 1 }
        var showsCounts: Bool { self == .regular || self == .tight }
        /// Where the first title starts: the column of the rows below, or the pane's edge when nothing else fits.
        var titleStart: CGFloat { self == .narrow ? Metrics.space4 : ClassicCloudDetailsView.indent }
    }

    static let height: CGFloat = 28
    private static let tabHeight: CGFloat = 20
    var onTab: ((Tab) -> Void)?
    /// The strip's right-click, on a tab or beside them.
    var menuOnRightClick: (() -> NSMenu?)?
    private var open: Tab?
    private var counts: [Tab: Int] = [:]
    private var tabs: [(tab: Tab, button: ClassicCloudPressButton, label: NSTextField)] = []

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Self.height) }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        for tab in Tab.allCases {
            let button = ClassicCloudPressButton(label: ClassicCloudStrings.tab(tab)), label = NSTextField(labelWithString: "")
            button.translatesAutoresizingMaskIntoConstraints = true
            button.onPress = { [weak self] in self?.onTab?(tab) }
            button.menuOnRightClick = { [weak self] in self?.menuOnRightClick?() }
            button.setAccessibilityIdentifier("cmux.classicCloud.tab.\(tab.rawValue)")
            label.lineBreakMode = .byTruncatingTail
            button.addSubview(label)
            addSubview(button)
            tabs.append((tab, button, label))
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func show(open: Tab?, counts: [Tab: Int]) {
        (self.open, self.counts) = (open, counts)
        for (tab, button, _) in tabs {
            button.isSelected = open == tab
            button.setAccessibilityLabel([ClassicCloudStrings.tab(tab), counts[tab].map { String($0) }].compactMap(\.self).joined(separator: " "))
        }
        needsLayout = true
    }

    func applyColors() { needsLayout = true }

    private func text(_ tab: Tab, counts showsCounts: Bool) -> NSAttributedString {
        let text = NSMutableAttributedString(string: ClassicCloudStrings.tab(tab), attributes: [
            .font: Typography.caption, .foregroundColor: open == tab ? Palette.textPrimary : Palette.textSecondary])
        if showsCounts, let count = counts[tab] {
            text.append(NSAttributedString(string: " \(count)", attributes: [.font: Typography.captionDigits, .foregroundColor: Palette.textTertiary]))
        }
        return text
    }

    override func menu(for event: NSEvent) -> NSMenu? { menuOnRightClick?() }

    override func layout() {
        super.layout()
        performWithTheme {
            for density in Density.allCases {
                let texts = tabs.map { text($0.tab, counts: density.showsCounts) }
                // A label's cell draws its text 2 pt in from each side.
                let widths = texts.map { ceil($0.size().width) + 4 }
                var x = density.titleStart - density.padding
                let end = x + widths.reduce(0) { $0 + $1 + 2 * density.padding } + density.gap * CGFloat(max(0, widths.count - 1))
                guard end <= bounds.width - 4 || density == .narrow else { continue }
                for (index, entry) in tabs.enumerated() {
                    let width = min(widths[index] + 2 * density.padding, max(0, bounds.width - x)), height = ceil(texts[index].size().height)
                    entry.label.attributedStringValue = texts[index]
                    entry.button.frame = NSRect(x: x, y: Self.height - Self.tabHeight - 2, width: width, height: Self.tabHeight)
                    entry.label.frame = NSRect(x: density.padding, y: ((Self.tabHeight - height) / 2).rounded(), width: max(0, width - 2 * density.padding), height: height)
                    x += width + density.gap
                }
                return
            }
        }
    }
}
