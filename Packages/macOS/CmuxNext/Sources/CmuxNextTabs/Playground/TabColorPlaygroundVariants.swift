import AppKit
import CmuxNextDesign

/// DEV and NIGHTLY (the Debug menu): every tab and workspace color style (``ColorStyle``, Debug Settings
/// `appearance.colorStyle`; Lawrence 2026-12-04, "we need to come up with better designs for tab/workspace colors, show
/// me many variations and i will pick the best one"). Every row is the real strip in one style: a pinned tab and tabs
/// in each palette color, one selected, one unread, one plain, so a mark reads at rest, selected and unread.
struct TabColorPlaygroundVariants {
    private let fixture = TabBarPlaygroundFixture()
    /// The colors the row's tabs take, in order; nil leaves a tab plain.
    static let tints: [GroupColor?] = [.red, .orange, .purple, .green, .blue, .cyan, .pink, .yellow, nil, .grey]

    var all: [TabBarPlaygroundVariant] {
        ColorStyle.allCases.map { style in
            let fixture = fixture
            return TabBarPlaygroundVariant(name: "\(style.title): \(style.summary)", isShipped: style == .current) { count in
                let model = fixture.model(count: count, pinned: 1)
                // The third tab is selected (the fixture's); the fourth is unread.
                model.tabs = model.tabs.enumerated().map { index, tab in
                    var tab = tab
                    tab.tint = Self.tints[index % Self.tints.count]
                    if index == 3 { tab.isUnread = true }
                    return tab
                }
                let strip = TabStripView(model: model)
                var metrics = TabStripMetrics.standard
                metrics.colorStyle = style
                strip.customMetrics = metrics
                return TabBarPlaygroundBar(strip: strip)
            }
        }
    }
}
