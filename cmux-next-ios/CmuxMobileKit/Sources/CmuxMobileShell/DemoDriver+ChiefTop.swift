#if os(iOS) && DEBUG
import CmuxMobileChief
import Foundation

/// `-cmux-mobile-demo chief-top`: Chief's conversation scrolled to the start of its history, where
/// the transcript's start row sits, and left there for captures. A UI test's drag never gets
/// there: the transcript keeps animating, so XCUITest waits for an idle app that never comes.
extension DemoDriver {
    func chiefTop() async {
        shell.tab = .home
        await pause(1.5)
        shell.homePath.append(ChiefRoute())
        await pause(3.0)
        ChiefDemoHook.shared.scroll(toTop: true)
        // An older page that arrived at the top moves the start: once more to it.
        await pause(1.5)
        ChiefDemoHook.shared.scroll(toTop: true)
    }
}
#endif
