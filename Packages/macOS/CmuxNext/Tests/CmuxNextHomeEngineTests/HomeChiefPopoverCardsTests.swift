import AppKit
@testable import CmuxNextHomeEngine
import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing

/// The Chief settings popover drawn as Messages' info panel: the engine rows in one card, the quick
/// controls in a card that hides with no row, the hairlines at the rows' label column, and the
/// More settings… card that reads as one of the rows above it.
@MainActor @Suite(.closesItsWindows) struct HomeChiefPopoverCardsTests {
    private static func card() -> HomeChiefSettingsView {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("chief-cards-\(UUID().uuidString)")
        return HomeChiefSettingsView(muxHome: home, source: HomeChiefLocalEngine(files: HomeChiefFiles(muxHome: home), connection: { nil }))
    }

    @Test func theEngineRowsShareOneCard() throws {
        let view = Self.card()
        for picker in [view.harness, view.model, view.effort, view.speed] {
            let row = try #require(picker.superview as? HomeChiefQuietRowView)
            #expect(row.superview === view.engineCard)
            #expect(!row.showsHoverFill, "a card row lifts its picker's ink, with no fill")
        }
    }

    @Test func theQuickCardHidesWithNoRow() {
        let view = Self.card()
        view.setPrimary(nil)
        #expect(view.quickRows.isHidden, "a Mac Chief with no quick row shows no empty card")
        view.addAppearanceRow("Quick", control: NSSwitch())
        #expect(!view.quickRows.isHidden)
    }

    @Test func listHairlinesStartAtTheLabelColumn() {
        let group = HomeChiefFormGroup(list: true)
        #expect(group.spacing == 0)
        #expect(group.hairlineInset == HomeChiefFormGroup.listInset + HomeChiefQuietRowView.horizontalPadding)
        let form = HomeChiefFormGroup()
        #expect(form.hairlineInset == HomeChiefFormGroup.padding, "the forms elsewhere keep their inset")
    }

    @Test func moreSettingsIsACardRow() throws {
        let view = Self.card()
        let button = view.moreSettingsButton
        #expect(button.layer?.cornerRadius == HomeChiefFormGroup.corner)
        let label = try #require(button.subviews.compactMap { $0 as? ThemedLabel }.first)
        #expect(label.font == Typography.body, "the rows' font")
        #expect(label.ink == .primary && label.themeColor == nil, "the rows' ink, not the accent")
    }

    @Test func footerHoverFollowsLayoutAndEnabledState() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let button = HomeChiefFooterButton(title: "More settings...", card: true)
        window.contentView?.addSubview(button)
        button.frame = NSRect(x: 20, y: 20, width: 296, height: 36)
        defer { PointerHover.setDebugPointer(nil, in: window); window.close() }
        PointerHover.setDebugPointer(NSPoint(x: 40, y: 40), in: window)
        #expect(button.isHovering)
        let frame = button.frame
        button.isEnabled = false
        #expect(!button.isHovering)
        button.isEnabled = true
        #expect(button.isHovering)
        #expect(button.frame == frame)
        button.frame.origin.y = 100
        button.layoutSubtreeIfNeeded()
        PointerHover.refresh(in: window)
        #expect(!button.isHovering)
        #expect(button.focusRingMaskBounds == button.bounds)
    }

}
