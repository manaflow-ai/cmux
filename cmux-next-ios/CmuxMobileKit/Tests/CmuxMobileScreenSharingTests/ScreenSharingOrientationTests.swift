#if os(iOS)
import CoreGraphics
import Testing
import UIKit
import CmuxMobileDesign
@testable import CmuxMobileScreenSharing

/// Away from a Mac's screen the app is portrait in the `phone` layout and turns in the `wide` one
/// (regular width and height: iPhone Duo's inner display), which people hold either way. The
/// layout comes from size classes only (``CmuxMobileLayoutClass``), never a screen size.
@Suite struct ScreenSharingOrientationTests {
    @Test func iPadAllowsAllOrientationsEvenInANarrowWindow() {
        for layout in [CmuxMobileLayoutClass.phone, .wide] {
            #expect(ScreenSharingOrientation.resting(layout, idiom: .pad) == .all)
        }
    }

    @Test func everyIPhoneScreenStaysPortraitHoweverItIsHeld() {
        // Portrait: compact × regular. Landscape: compact × compact, or regular × compact on a
        // Plus or Pro Max. iPhone Duo's cover display reads the same.
        for (h, v) in [(UIUserInterfaceSizeClass.compact, UIUserInterfaceSizeClass.regular),
                       (.compact, .compact), (.regular, .compact)] {
            #expect(ScreenSharingOrientation.resting(CmuxMobileLayoutClass(horizontal: h, vertical: v), idiom: .phone) == .portrait)
        }
    }

    @Test func iPhoneDuosInnerDisplayTurnsInEitherOrientation() {
        // Regular × regular in portrait (669 × 951 pt) and landscape (951 × 669 pt).
        #expect(ScreenSharingOrientation.resting(CmuxMobileLayoutClass(horizontal: UIUserInterfaceSizeClass.regular, vertical: .regular), idiom: .phone) == .allButUpsideDown)
    }

    @Test func halfOfTheInnerDisplayInSplitViewIsAPhoneLayout() {
        #expect(CmuxMobileLayoutClass(horizontal: UIUserInterfaceSizeClass.compact, vertical: .regular) == .phone)
    }

    @Test func noSizeClassYetIsPortrait() {
        #expect(ScreenSharingOrientation.resting(CmuxMobileLayoutClass(horizontal: UIUserInterfaceSizeClass.unspecified, vertical: .unspecified), idiom: .phone) == .portrait)
    }

    /// UIKit calls a refused geometry request's error handler on a background queue. A handler
    /// isolated to the main actor traps there (step aed9d983: three crashes in
    /// `ScreenSharingOrientation.update()`); this one runs on a background queue and returns.
    @Test func aRefusedPortraitRequestsHandlerRunsOffTheMainQueue() async {
        let handler = ScreenSharingOrientation.ignoreGeometryError
        let ran: Bool = await withCheckedContinuation { done in
            DispatchQueue.global(qos: .default).async {
                handler(NSError(domain: "UISceneErrorDomain", code: 100))
                done.resume(returning: !Thread.isMainThread)
            }
        }
        #expect(ran, "the handler ran on the main thread, so the test proves nothing")
    }
}
#endif
