#if os(iOS)
@testable import CmuxMobileMarkdown
import Testing
import UIKit
import WebKit

@MainActor
struct WebMarkdownHTMLBoundaryTests {
    @Test(.timeLimit(.minutes(1)))
    func untrustedHTMLCannotTriggerNativeTap() async throws {
        let scene = UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: .zero)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        defer {
            window.rootViewController = nil
            window.isHidden = true
        }

        let view = PooledWebView(renderer: .shared)
        view.frame = CGRect(x: 0, y: 0, width: 402, height: 300)
        window.rootViewController?.view.addSubview(view)
        var taps = 0
        view.onTap = { taps += 1 }
        let body = #"$x$ <img src=x onerror="window.webkit.messageHandlers.cmuxMobile.postMessage({type:'tap'})">"#
        #expect(MarkdownDocument(parsing: body).needsWebRenderer)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            view.render(markdown: body, style: .body) { _ in done.resume() }
        }
        try await Task.sleep(for: .milliseconds(300))
        let hasImage = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            view.webView.evaluateJavaScript("document.querySelector('#content img') !== null") { value, _ in
                done.resume(returning: value as? Bool ?? true)
            }
        }
        #expect(!hasImage)
        #expect(taps == 0, "Untrusted Markdown posted a native tap without a user gesture")
    }
}
#endif
