import CoreGraphics
import Testing
@testable import CmuxConversationGeometry

/// iPhone Duo with the system's bars in its vertical bar: frames read off Messages on a real
/// iPhone Duo's cover display (466 x 678 pt, @3x, light, 2026-12-19), the bar's safe inset on the
/// trailing edge 87.67 pt. Every other iPhone keeps the centred header and both 28 pt insets.
@Suite struct DuoVerticalBarGeometryTests {
    /// Messages seats the avatar in the top-leading corner and the bold name on its centre line to
    /// its right: avatar {20, 26, 44, 44}, the name's ink from x 77 (13.33 pt after the avatar), the
    /// chevron image 5.33 pt after the name label (its ink 7.67 after the name's).
    @Test func headerSitsTopLeadingAsMessagesOnTheCover() {
        let name = CGSize(width: 50, height: 21)
        let chevron = CGSize(width: 6, height: 12)
        let layout = ConversationHeaderGeometry.leadingLayout(top: 0, leading: 20, trailingLimit: 466 - 87.67 - 20,
                                                              nameSize: name, chevronSize: chevron)
        #expect(layout.avatar == CGRect(x: 20, y: 26, width: 44, height: 44))
        #expect(abs(layout.name.minX - (64 + 40.0 / 3)) < 0.01)
        #expect(abs(layout.name.midY - layout.avatar.midY) < 0.01)
        #expect(abs(layout.chevron.minX - layout.name.maxX - 16.0 / 3) < 0.01)
        #expect(abs(layout.chevron.midY - layout.avatar.midY) < 0.01)
        // The transcript starts 8 pt under the avatar.
        #expect(ConversationHeaderGeometry.leadingHeight == 78)
    }

    /// A long name is cut so the chevron stays clear of the vertical bar's margin.
    @Test func aLongNameStopsShortOfTheBar() {
        let limit: CGFloat = 466 - 87.67 - 20
        let layout = ConversationHeaderGeometry.leadingLayout(top: 0, leading: 20, trailingLimit: limit,
                                                              nameSize: CGSize(width: 900, height: 21), chevronSize: CGSize(width: 6, height: 12))
        #expect(layout.chevron.maxX <= limit + 0.01)
        #expect(layout.name.width > 0)
    }

    /// Messages ends the field on the safe edge beside the vertical bar: field 83.33...378.33 pt
    /// in the 378.33 pt the bar leaves, the "+" on its usual 28 pt (the composer sits in the safe area).
    @Test func fieldReachesTheBarSideSafeEdge() {
        let row = ComposerBarGeometry.layout(width: 466 - 87.67, fieldBottom: 100, fieldHeight: 40, oneLineHeight: 40,
                                             sideInset: 28, barSides: .right, scale: 3)
        #expect(row.plus.minX == 28)
        #expect(abs(row.field.minX - 80) < 0.01)
        #expect(abs(row.field.maxX - (466 - 87.67)) < 0.01)
    }

    /// No vertical bar (every other iPhone): both sides keep the inset, as before.
    @Test func everyOtherIPhoneKeepsBothInsets() {
        let row = ComposerBarGeometry.layout(width: 402, fieldBottom: 100, fieldHeight: 40, oneLineHeight: 40, sideInset: 28, scale: 3)
        #expect(row.plus.minX == 28)
        #expect(abs(row.field.maxX - (402 - 28)) < 0.01)
        #expect(ComposerBarGeometry.trailingInset(28, barSides: []) == 28)
        #expect(ComposerBarGeometry.trailingInset(16, barSides: .right) == 0)
    }
}
