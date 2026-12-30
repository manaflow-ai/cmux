#if canImport(UIKit)
import Testing
import UIKit
@testable import CmuxMobileSupport

@Suite @MainActor struct MobileComposerPullTests {
    @Test func driverLivesInPaddingViewWhilePanAttachesToBar() {
        let paddingView = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let bar = UIView(frame: CGRect(x: 0, y: 700, width: 390, height: 80))
        paddingView.addSubview(bar)

        let pull = MobileComposerPull(bar: bar, paddingView: paddingView)

        #expect(pull.driver.superview === paddingView)
        #expect(pull.driver.superview !== bar)
        #expect(pull.pan.view === bar)
    }

    @Test func descendantTextViewPanRequiresPullPanToFail() throws {
        let paddingView = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let bar = UIView(frame: CGRect(x: 0, y: 700, width: 390, height: 120))
        let textView = UITextView(frame: CGRect(x: 8, y: 8, width: 374, height: 100))
        let outsideTextView = UITextView(frame: CGRect(x: 8, y: 100, width: 374, height: 100))
        bar.addSubview(textView)
        paddingView.addSubview(bar)
        paddingView.addSubview(outsideTextView)

        let pull = MobileComposerPull(bar: bar, paddingView: paddingView)
        let delegate = try #require(pull.pan.delegate)

        #expect(delegate.gestureRecognizer?(pull.pan, shouldBeRequiredToFailBy: textView.panGestureRecognizer) == true)
        #expect(delegate.gestureRecognizer?(pull.pan, shouldBeRequiredToFailBy: outsideTextView.panGestureRecognizer) == false)

        let tap = UITapGestureRecognizer()
        textView.addGestureRecognizer(tap)
        #expect(delegate.gestureRecognizer?(pull.pan, shouldBeRequiredToFailBy: tap) == false)
    }
}
#endif
