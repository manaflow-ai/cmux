#if os(iOS) && DEBUG
import Foundation

/// DEBUG choreography for simulator recordings (the app's `-cmux-mobile-demo` scenes): nothing taps
/// the screen there, so a scene posts `tabMenu` to open the active chip's drawer (`TabDrawer`) the
/// way a tap does (`userInfo[openKey] = false` closes it), and `pageSwipe` to swipe the page
/// sideways the way a finger does (`ContentPaging`).
public struct TabsKitDemo {
    public init() {}
    public static let tabMenu = Notification.Name("CmuxTabsKit.demo.tabMenu")
    public static let openKey = "open"
    /// `userInfo[translationKey]`: the finger's travel in points as a `CGFloat` (negative toward
    /// the leading edge: the next tab); `userInfo[durationKey]`: seconds, a `Double`.
    public static let pageSwipe = Notification.Name("CmuxTabsKit.demo.pageSwipe")
    public static let translationKey = "translation"
    public static let durationKey = "duration"
    /// `userInfo[flingKey] = true`: a flick, not a placed drag: the finger moves at one speed and
    /// lifts still moving (`translation / duration` points per second), as a quick swipe does.
    public static let flingKey = "fling"
}
#endif
