import AppKit
@testable import CmuxNextBrowser
@testable import CmuxNextDesign
import Testing

@MainActor
@Suite struct BrowserNoticeRebuildFastPathTests {
    @Test func unchangedStyleOrActionTitleSkipsToastRebuildAndRunsLatestClosure() throws {
        let styles = CmuxToastStyleStore(defaults: nil)
        styles.pick(.standard)
        let notice = BrowserNoticeView(styles: styles)
        notice.text = "WebKit fallback active"

        let initialToast = try #require(notice.toastView)
        // Re-setting action to nil or re-applying the same style preserves the toast view instance.
        notice.action = nil
        notice.toastStyleDidChange(.standard)
        #expect(notice.toastView === initialToast)

        // Adding an action rebuilds once; updating only the closure with the same title preserves toastView.
        var calls: [Int] = []
        notice.action = (title: "Retry", run: { calls.append(1) })
        let actionToast = try #require(notice.toastView)
        #expect(actionToast !== initialToast)

        notice.action = (title: "Retry", run: { calls.append(2) })
        #expect(notice.toastView === actionToast)
        actionToast.actionButton?.performClick(nil)
        #expect(calls == [2])

        // Changing action title or toast style invalidates the key and rebuilds.
        notice.action = (title: "Reload", run: { calls.append(3) })
        let renamedToast = try #require(notice.toastView)
        #expect(renamedToast !== actionToast)

        styles.pick(.compact)
        #expect(notice.toastView !== renamedToast)
        #expect(notice.toastView?.style == .compact)
    }
}
