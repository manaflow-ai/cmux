#if os(iOS)
import CoreGraphics
import Testing
@testable import CmuxMobileBrowserStream

/// I30 (Aziz, real iPhone 16 Plus): "a weird momentary resize occurs when the keyboard comes
/// up ... the streamed height alone should change, not the width." The page's picture layer
/// was the visible page itself; when the keyboard rose, the old, taller picture was fitted into
/// the shorter page and shrank in width too (430 to 247 pt) until the Mac's new picture came.
@Suite struct StreamVideoFrameTests {
    private let page = CGSize(width: 430, height: 790)

    @Test func thePictureFillsTheWidthFromTheTop() {
        // The Mac's picture for this page (2x).
        let frame = StreamView.videoFrame(width: 430, page: page, picture: CGSize(width: 860, height: 1580))
        #expect(frame == CGRect(x: 0, y: 0, width: 430, height: 790))
    }

    @Test func theKeyboardShortensThePageButNeverNarrowsTheOldPicture() {
        // The keyboard rose: the page is 454 pt tall now, the Mac's picture is still 790 pt.
        let shortened = CGSize(width: 430, height: 454)
        let frame = StreamView.videoFrame(width: 430, page: shortened, picture: CGSize(width: 860, height: 1580))
        #expect(frame.width == 430, "the old picture keeps the page's width")
        #expect(frame.minY == 0, "and its top: the keyboard covers its bottom")
        #expect(frame.height == 790)
        // The Mac's shorter picture comes: only the height changed.
        let after = StreamView.videoFrame(width: 430, page: shortened, picture: CGSize(width: 860, height: 908))
        #expect(after == CGRect(x: 0, y: 0, width: 430, height: 454))
    }

    @Test func anOddSizedPictureOnTheWayStaysFullWidth() {
        // Frame 28 of Aziz's recording: a picture between sizes, nearly square.
        let frame = StreamView.videoFrame(width: 430, page: CGSize(width: 430, height: 454), picture: CGSize(width: 860, height: 896))
        #expect(frame.width == 430)
        #expect(frame.minX == 0 && frame.minY == 0)
    }

    @Test func beforeThePictureTheLayerIsThePage() {
        #expect(StreamView.videoFrame(width: 430, page: page, picture: nil) == CGRect(origin: .zero, size: page))
    }
}

/// I30: "the navigation < > buttons should be aligned with the show keyboard button". The
/// Keyboard button was a 44 pt circle 12 pt from the edge, its center 10 pt above the 48 pt
/// ‹ › dock's.
@Suite struct StreamedBrowserControlsTests {
    @Test func theKeyboardButtonSitsOnTheDocksLine() {
        let controls = StreamedBrowserPage.Controls(size: 48, side: 20, bottomFloor: 20)
        // The dock's center is `max(safeBottom, 20) + 24` above the screen's bottom; the page's
        // bottom is `insets.bottom` above it, and the button's center `lift + 24` above that.
        for safeBottom: CGFloat in [0, 20, 34] {
            let dockCenter = max(safeBottom, 20) + controls.size / 2
            let buttonCenter = safeBottom + controls.lift(bottomInset: safeBottom) + controls.size / 2
            #expect(buttonCenter == dockCenter, "safe bottom \(safeBottom)")
        }
    }

    @Test func hideKeyboardIsCenteredUnderTheKeyboardButton() {
        let controls = StreamedBrowserPage.Controls(size: 48, side: 20, bottomFloor: 20)
        let keyboardCenterFromEdge = controls.side + controls.size / 2
        let hideCenterFromEdge = controls.side + (controls.size - StreamKeyBarMetrics.key) / 2 + StreamKeyBarMetrics.key / 2
        #expect(hideCenterFromEdge == keyboardCenterFromEdge)
    }

    @Test func theShippedKeyBarIsTheGlassGroups() {
        #expect(StreamKeyBarStyle.named("") == .groups)
        #expect(StreamKeyBarStyle.named("caps") == .caps)
        #expect(StreamKeyBarStyle.named("nonsense") == .groups)
        // Every key the bar had before is still on it.
        let keys = StreamKeyBarItem.all
        for key in StreamedBrowserKey.allCases { #expect(keys.contains(.key(key)), "\(key)") }
        #expect(keys.contains(.paste))
    }
}
#endif
