import AppKit
@testable import CmuxNextHomeEngine
import CmuxNextDesign
import Foundation
import Testing

/// The Chief's profile drawn as Messages' info pane (cmux issue 74459 follow-up, the person's reference: Messages' right
/// info pane, "it should just look like this ideally, except we design it so you can change the settings"): the round
/// actions under the name, the text tabs at the groups' edge, and one inset group shape for every group.
@MainActor @Suite(.serialized) struct HomeChiefInfoPaneTests {
    private static func card() -> HomeChiefSettingsView {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("chief-info-pane-\(UUID().uuidString)", isDirectory: true)
        let card = HomeChiefSettingsView(muxHome: home, source: HomeChiefLocalEngine(files: HomeChiefFiles(muxHome: home), connection: { nil }))
        card.addAppearanceRow("Show Chief Pet", control: NSSwitch())
        return card
    }

    private static func subviews(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { subviews(of: $0) }
    }

    /// cmux issue 74459 follow-up ("it should just look like this ideally", Messages' info pane): the tabs are Messages'
    /// text tabs, not tiles. One height, side by side from the groups' leading edge, the chosen one alone on a fill,
    /// each as wide as its name at the chosen weight (choosing one moves nothing), with the shared button corner.
    @Test func theTabsAreMessagesTextTabsAtTheGroupsEdge() throws {
        let card = Self.card()
        let panel = HomeChiefProfileView(settings: card)
        panel.frame = NSRect(x: 0, y: 0, width: HomeChiefSettingsView.width, height: 800)
        panel.layoutSubtreeIfNeeded()
        let tabs = try HomeChiefProfileTab.allCases.map { try #require(panel.tabs.button($0)) }
        #expect(tabs.allSatisfy { $0.frame.height == HomeChiefInfoPane.tabHeight }, "one text tab's height")
        #expect(tabs.allSatisfy { $0.layer?.cornerRadius == Metrics.buttonCornerRadius }, "every button's corner")
        let widths = tabs.map(\.frame.width)
        for tab in HomeChiefProfileTab.allCases {
            panel.tabs.button(tab)?.performClick(nil)
            panel.layoutSubtreeIfNeeded()
            #expect(tabs.map(\.frame.width) == widths, "choosing \(tab) moves no tab")
            for (other, button) in zip(HomeChiefProfileTab.allCases, tabs) {
                #expect((button.layer?.backgroundColor != nil) == (other == tab), "only the chosen tab has a fill")
            }
        }
        panel.select(.details)
        panel.layoutSubtreeIfNeeded()
        let first = tabs[0].convert(tabs[0].bounds, to: panel)
        let group = try #require(Self.subviews(of: card.sections[.details]).lazy.compactMap { $0 as? HomeChiefFormGroup }.first)
        let groupEdge = group.convert(group.bounds, to: panel).minX
        #expect(abs(first.minX - groupEdge) < 1, "the tabs start at the groups' leading edge (\(first.minX), \(groupEdge))")
        #expect(tabs.map { $0.accessibilityLabel() ?? "" } == HomeChiefProfileTab.allCases.map(\.title))
    }

    /// Messages' info pane has round call, video and mail actions under the name: the popover's are Change Picture,
    /// Show Memory and All Chief Settings, one size, circles, centered under the name, each doing what its name says.
    /// The expanded page has none.
    @Test func theHeaderHasMessagesRoundActions() throws {
        let card = Self.card()
        var memory = 0, settings = 0
        card.onShowMemory = { memory += 1 }
        card.onAllSettings = { settings += 1 }
        let panel = HomeChiefProfileView(settings: card)
        panel.frame = NSRect(x: 0, y: 0, width: HomeChiefSettingsView.width, height: 800)
        panel.layoutSubtreeIfNeeded()
        let circles = panel.actions.arrangedSubviews.compactMap { $0 as? HomeChiefActionCircle }
        #expect(circles.map { $0.accessibilityIdentifier() } == ["cmux.home.chief.changePicture", "cmux.home.chief.showMemory",
                                                               "cmux.home.chief.allSettings"])
        #expect(circles.map { $0.accessibilityLabel() ?? "" } == [HomeEngineStrings.changePicture, HomeEngineStrings.showMemory,
                                                                HomeEngineStrings.allChiefSettings])
        let side = HomeChiefInfoPane.actionSide
        #expect(circles.allSatisfy { $0.frame.size == NSSize(width: side, height: side) && $0.layer?.cornerRadius == side / 2 })
        let row = panel.actions.convert(panel.actions.bounds, to: panel)
        #expect(abs(row.midX - panel.bounds.midX) < 1, "the actions sit centered under the name")
        let name = panel.nameLabel.convert(panel.nameLabel.bounds, to: panel)
        #expect(row.minY > name.maxY, "the actions are under the name")
        circles[1].performClick(nil)
        circles[2].performClick(nil)
        #expect(memory == 1 && settings == 1)
        #expect(panel.nameLabel.font?.pointSize ?? 0 > TypeScale.heading, "the name is a step above the heading, as Messages titles it")
        #expect(panel.avatar.frame.width == HomeChiefInfoPane.avatarSize)
        #expect(HomeChiefProfileView().actions.isHidden, "the expanded page has no actions")
    }

    /// A round glyph button is a circle on screen, not an oval: an image-only NSButton reports its SF Symbol's alignment
    /// insets, so a side constraint sized the alignment rect and the drawn frame came out up to 8.5 pt taller (the
    /// actions measured 36 × 41.5 to 36.5 × 44.5). Every glyph the profile draws in a circle, at its own symbol size.
    @Test func everyRoundGlyphButtonIsACircleOnScreen() {
        let cases: [(HomeChiefCardButton, CGFloat)] = ["camera", "brain", "gearshape"].map {
            (HomeChiefActionCircle(label: $0, symbol: $0, identifier: $0, target: NSObject(), action: #selector(NSObject.copy)),
             HomeChiefInfoPane.actionSide)
        } + ["xmark", "arrow.up.left.and.arrow.down.right"].map {
            (HomeChiefCardCloseButton(label: $0, target: NSObject(), action: #selector(NSObject.copy), size: 32, symbol: $0), 32)
        }
        for (button, side) in cases {
            let row = NSStackView(views: [button])
            row.alignment = .centerY
            row.frame = NSRect(x: 0, y: 0, width: 200, height: 100)
            row.layoutSubtreeIfNeeded()
            #expect(button.frame.size == NSSize(width: side, height: side), "\(button.accessibilityLabel() ?? "") is \(button.frame.size)")
            #expect(button.alignmentRectInsets.top == 0 && button.alignmentRectInsets.bottom == 0)
        }
    }

    /// Every group of the profile is one of Messages' inset groups: the pane's corner and padding, a row's hairline
    /// inset as its rows are.
    @Test func everyGroupIsAMessagesInsetGroup() throws {
        let card = Self.card()
        let groups = HomeChiefProfileTab.allCases.flatMap { Self.subviews(of: card.sections[$0]).compactMap { $0 as? HomeChiefFormGroup } }
        #expect(groups.count >= 3, "Details, Agent and Appearance")
        for group in groups {
            #expect(group.layer?.cornerRadius == HomeChiefInfoPane.groupCorner)
            #expect(group.edgeInsets.left == HomeChiefInfoPane.groupPadding && group.edgeInsets.right == HomeChiefInfoPane.groupPadding)
            #expect(group.spacing == HomeChiefInfoPane.groupRowGap)
        }
    }
}
