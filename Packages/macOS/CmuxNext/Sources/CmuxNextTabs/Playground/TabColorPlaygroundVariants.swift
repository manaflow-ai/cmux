import AppKit
import CmuxNextDesign

/// DEV and NIGHTLY (the Debug menu): colored tabs in the real strip, in their glass tint (`TabCell+Glass`; Lawrence
/// 2026-12-05 picked it from the color styles in #75022). A pinned tab and tabs in each palette color, one selected,
/// one unread, one plain, so the tint reads at rest, selected and unread.
struct TabColorPlaygroundVariants {
    private let fixture = TabBarPlaygroundFixture()
    /// The colors the row's tabs take, in order; nil leaves a tab plain.
    static let tints: [GroupColor?] = [.red, .orange, .purple, .green, .blue, .cyan, .pink, .yellow, nil, .grey]

    var all: [TabBarPlaygroundVariant] {
        let fixture = fixture
        return [TabBarPlaygroundVariant(name: "Glass Tint: a colored tab washed in its color, lit along its top edge", isShipped: true) { count in
            let model = fixture.model(count: count, pinned: 1)
            // The third tab is selected (the fixture's); the fourth is unread.
            model.tabs = model.tabs.enumerated().map { index, tab in
                var tab = tab
                tab.tint = Self.tints[index % Self.tints.count]
                if index == 3 { tab.isUnread = true }
                return tab
            }
            return TabBarPlaygroundBar(strip: TabStripView(model: model))
        }]
    }
}
