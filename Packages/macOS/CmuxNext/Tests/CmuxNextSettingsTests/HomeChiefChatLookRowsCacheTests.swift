import AppKit
@testable import CmuxNextSettings
import Testing

@MainActor
@Suite(.serialized)
struct HomeChiefChatLookRowsCacheTests {
    @Test func showSkipsRedundantControlWritesAndRecoversFromExternalDrift() {
        let rows = HomeChiefChatLookRows(settings: { nil }, openColors: {}, chatColorsTitle: "Chat Colors")
        let choices = HomeChiefChatLookRows.choices
        let firstStyle = choices.first?.value ?? "imessage"
        let secondStyle = choices.dropFirst().first?.value ?? firstStyle

        let first = HomeChiefChatLookRows.Shown(style: firstStyle, managed: false)
        rows.show(first)
        #expect(rows.applyCount == 1)

        // Repeat show with identical Shown value and aligned control is a cache hit.
        rows.show(first)
        #expect(rows.applyCount == 1)

        // Changing managed state invalidates and updates enabled state.
        let managed = HomeChiefChatLookRows.Shown(style: firstStyle, managed: true)
        rows.show(managed)
        #expect(rows.applyCount == 2)
        #expect(!rows.style.isEnabled)
        rows.show(managed)
        #expect(rows.applyCount == 2)

        // External enabled drift invalidates the fast path and restores disabled state.
        rows.style.isEnabled = true
        rows.show(managed)
        #expect(rows.applyCount == 3)
        #expect(!rows.style.isEnabled)

        // Switching style updates selection cleanly.
        if secondStyle != firstStyle {
            let switched = HomeChiefChatLookRows.Shown(style: secondStyle, managed: false)
            rows.show(switched)
            #expect(rows.applyCount == 4)
            #expect(rows.style.selectedItem?.representedObject as? String == secondStyle)
        }
    }
}
