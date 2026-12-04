#if os(iOS)
@testable import CmuxMobileMarkdown
import Foundation
import Testing
import UIKit

/// In the bound suite (serialized with it: a web view made here would count in another test's census).
extension FeedWebEngineBoundTests {
    /// cmux#72002: a web view whose page template fails to load loads it again and paints. Before, nothing loaded it
    /// again: the page never said it was ready, so the view never rendered, measured or painted, and a row holding it
    /// showed its text for good (a Feed that never came to rest with every row on screen holding its web view). Here
    /// the view's first load is of a page that is not there (`failingTemplateLoads`, DEBUG). The view is made
    /// directly, not through the renderer, whose ready pool would hand out one already loaded.
    @Test func aWebViewWhoseTemplateFailsToLoadLoadsItAgainAndPaints() async {
        let scene = UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: .zero)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 400)
        window.makeKeyAndVisible()
        PooledWebView.failingTemplateLoads = 1
        let web = PooledWebView(renderer: Self.renderer)
        let injected = PooledWebView.failingTemplateLoads == 0
        PooledWebView.failingTemplateLoads = 0
        web.frame = CGRect(x: 0, y: 0, width: 360, height: 200)
        window.addSubview(web)
        web.reveals = true
        web.render(markdown: "A body with math: $\\frac{a}{b}$, drawn once its page has loaded.", style: .body)
        await Self.wait(seconds: 15, in: window) { web.isPainted }
        Self.report("template-fail", "injected=\(injected) painted=\(web.isPainted) page{\(web.pageTraceLine)}")
        #expect(injected, "the web view did not take the failing load")
        #expect(web.pageTrace.failed >= 1, "the first load did not fail: \(web.pageTraceLine)")
        #expect(web.isPainted, "a web view whose template failed to load never painted: \(web.pageTraceLine)")
        web.removeFromSuperview()
        window.isHidden = true
    }
}
#endif
