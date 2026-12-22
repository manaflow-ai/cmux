#if os(iOS)
import CoreGraphics
import Testing
@testable import CmuxMobileChief

/// Aziz, iPhone Duo folded (2026-12-21): tapping Chief's avatar or name did nothing. The navigation
/// bar spans the header's top row there (its items moved to the vertical bar) and took the touch;
/// its only target was an 80 pt square in the row's middle, where the centred header's avatar is
/// on other iPhones, over nothing on the Duo's leading header. The bar's target now spans the row
/// and opens Chief's settings for a tap on the avatar or the name.
@Suite struct ChiefHeaderInfoTargetTests {
    /// The Duo cover display's leading header: the avatar at 20 pt, the name and chevron to 140 pt.
    private let header = CGRect(x: 20, y: 26, width: 120, height: 44)

    @Test func aTapOnTheAvatarOrTheNameOpensSettings() {
        for x: CGFloat in [20, 42, 98, 140] {
            #expect(ChiefHeaderInfoTarget.opens(at: CGPoint(x: x, y: 47), leadingFrame: header), "x \(x)")
        }
    }

    @Test func theRestOfTheRowStaysInert() {
        // The row's middle (the old target's place) and past the name do nothing, as Messages' do.
        for x: CGFloat in [160, 233, 300] {
            #expect(!ChiefHeaderInfoTarget.opens(at: CGPoint(x: x, y: 47), leadingFrame: header), "x \(x)")
        }
    }
}
#endif
