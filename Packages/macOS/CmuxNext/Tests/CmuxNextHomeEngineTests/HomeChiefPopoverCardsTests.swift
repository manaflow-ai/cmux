import AppKit
@testable import CmuxNextHomeEngine
import CmuxNextDesign
import Foundation
import Testing

/// The Chief settings popover drawn as a native macOS popover (cmux issue 78073): AppKit pop-up buttons in
/// plain rows on the popover's glass (no web-style cards, rims or hairlines), the system's type sizes in the
/// header, and `More Settings…` as a menu item under a separator.
@MainActor @Suite struct HomeChiefPopoverCardsTests {
    private static func card() -> HomeChiefSettingsView {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("chief-cards-\(UUID().uuidString)")
        return HomeChiefSettingsView(muxHome: home, source: HomeChiefLocalEngine(files: HomeChiefFiles(muxHome: home), connection: { nil }))
    }

    @Test func theEngineRowsShareOneList() throws {
        let view = Self.card()
        for picker in [view.harness, view.model, view.effort, view.speed] {
            let row = try #require(picker.superview as? HomeChiefQuietRowView)
            #expect(row.superview === view.engineCard)
            #expect(!row.showsHoverFill, "a list row has no fill of its own: the picker is the control")
        }
    }

    /// Each picker is AppKit's pop-up button with its own bezel and chevrons, never a hand-drawn pill.
    @Test func thePickersAreNativePopUpButtons() throws {
        let view = Self.card()
        for picker in [view.harness, view.model, view.effort, view.speed] {
            let button = picker as NSPopUpButton
            #expect(button.isBordered, "AppKit draws the bezel")
            #expect(button.bezelStyle == .push)
            #expect(button.controlSize == HomeChiefPicker.size)
            #expect(!button.pullsDown, "a pop-up button, not a pull-down menu")
            #expect((button.cell as? NSPopUpButtonCell)?.arrowPosition == .arrowAtBottom, "the system's chevrons")
            let row = try #require(picker.superview as? HomeChiefQuietRowView)
            #expect(button.font == row.label.font, "the picker's title reads as the label beside it")
        }
    }

    @Test func thePickersFollowTheRowsTextSize() {
        #expect(HomeChiefPicker.font == Typography.body)
        #expect(HomeChiefPicker.make().font == Typography.body)
    }

    @Test func theQuickListHidesWithNoRow() {
        let view = Self.card()
        view.setPrimary(nil)
        #expect(view.quickRows.isHidden, "a Mac Chief with no quick row shows no empty list")
        view.addAppearanceRow("Quick", control: NSSwitch())
        #expect(!view.quickRows.isHidden)
    }

    /// The popover's lists are plain: no fill, rim or hairline. The forms elsewhere keep their grouped look.
    @Test func listsArePlainAndFormsStayGrouped() {
        let list = HomeChiefFormGroup(list: true)
        #expect(list.isList)
        #expect(list.spacing == 0)
        #expect(list.layer?.backgroundColor == nil, "no card fill behind the popover's rows")
        #expect(list.layer?.borderWidth == 0, "no card rim")
        let form = HomeChiefFormGroup()
        #expect(!form.isList)
        #expect(form.layer?.backgroundColor != nil, "a form elsewhere keeps its grouped fill")
        #expect(form.hairlineInset == HomeChiefFormGroup.padding, "the forms elsewhere keep their inset")
    }

    @Test func aListDrawsNoHairlinesBetweenItsRows() {
        let list = HomeChiefFormGroup(list: true)
        let form = HomeChiefFormGroup()
        for group in [list, form] {
            group.frame = NSRect(x: 0, y: 0, width: 280, height: 100)
            for title in ["One", "Two", "Three"] {
                group.add(HomeChiefQuietRowView.card(title: title, control: NSSwitch()))
            }
            group.layoutSubtreeIfNeeded()
            group.layout()
        }
        #expect(list.shownHairlines == 0)
        #expect(form.shownHairlines == 2, "a grouped form still rules its rows")
    }

    /// `More Settings…` is the popover's last menu item: no card at rest, the rows' font and ink, under a separator.
    @Test func moreSettingsIsAMenuItemUnderASeparator() throws {
        let view = Self.card()
        let button = view.moreSettingsButton
        #expect(button.layer?.backgroundColor == nil, "no fill at rest, as a menu item")
        #expect(button.layer?.borderWidth == 0, "no rim")
        #expect(button.layer?.cornerRadius == Metrics.buttonCornerRadius, "the highlight's corner, as a menu item's")
        let label = try #require(button.subviews.compactMap { $0 as? ThemedLabel }.first)
        #expect(label.font == Typography.body, "the rows' font")
        #expect(label.ink == .primary && label.themeColor == nil, "the rows' ink, not the accent")
        let bar = view.footerBar
        let separator = try #require(bar.subviews.first { $0.accessibilityIdentifier() == "cmux.home.chief.allSettings.separator" })
        #expect(separator is HomeChiefHairlineView)
        bar.frame = NSRect(x: 0, y: 0, width: HomeChiefSettingsView.width, height: bar.fittingSize.height)
        bar.layoutSubtreeIfNeeded()
        #expect(separator.frame.maxY <= button.frame.minY || separator.frame.minY >= button.frame.maxY, "the separator sits apart from the item")
        #expect(button.frame.height == HomeChiefFooterButton.itemHeight)
    }

    /// Apple's title case and ellipsis, as a menu item that opens a window is named.
    @Test func moreSettingsIsTitledAsAMenuItem() {
        #expect(HomeEngineStrings.moreSettings.hasSuffix("\u{2026}"), "the ellipsis character, not three dots")
        #expect(!HomeEngineStrings.moreSettings.contains("..."))
    }

    /// The header in the system's sizes: the title size semibold for the name, the small size for the host line.
    @Test func theHeaderUsesTheSystemTypeSizes() {
        let view = Self.card()
        #expect(HomeChiefNameControl.font.pointSize == TypeScale.title)
        #expect(HomeChiefNameControl.font.pointSize < TypeScale.heading, "smaller than a page heading")
        #expect(view.nameField.font == HomeChiefNameControl.font)
        #expect(view.place.font?.pointSize == TypeScale.caption)
        #expect(view.place.ink == .secondary)
        #expect(HomeChiefSettingsView.avatarSize == 48)
    }
}
