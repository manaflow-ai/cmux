#if os(iOS)
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileArtifacts

/// Artifact HTML thumbnails (`HTMLSnapshotter`) and artifact previews (`WebPreview`) must reuse
/// a bounded pool of `WKWebView`s instead of spawning a fresh WebContent process per item.
@MainActor @Suite(.serialized) struct ArtifactWebViewBoundTests {
    @Test func htmlSnapshotterReusesPooledWebViewsAcrossSnapshots() async {
        HTMLSnapshotter.setPaused(false)
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        let createdBefore = HTMLSnapshotter.webViewsCreated

        for i in 0..<6 {
            _ = await HTMLSnapshotter.snapshot(
                html: "<!doctype html><html><body style=\"background:#eee\"><h1>Artifact \(i)</h1></body></html>",
                scale: 1
            )
        }

        let created = HTMLSnapshotter.webViewsCreated - createdBefore
        #expect(created <= HTMLSnapshotter.limit,
                "HTMLSnapshotter created \(created) WKWebViews for 6 sequential thumbnails (expected <= \(HTMLSnapshotter.limit))")
        #expect(HTMLSnapshotter.liveWebViewCount <= HTMLSnapshotter.limit,
                "HTMLSnapshotter kept \(HTMLSnapshotter.liveWebViewCount) live WKWebViews (expected <= \(HTMLSnapshotter.limit))")

        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        #expect(HTMLSnapshotter.liveWebViewCount == 0,
                "memory warning left \(HTMLSnapshotter.liveWebViewCount) idle HTMLSnapshotter WKWebViews")
    }

    private struct PreviewHost: View {
        let step: Int
        var body: some View {
            if step >= 0 {
                WebPreview(mode: .html("<!doctype html><html><body><p>Preview \(step)</p></body></html>"))
                    .id(step)
            } else {
                Color.clear
            }
        }
    }

    @Test func webPreviewReusesAndCapsPooledWebViews() async {
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let host = UIHostingController(rootView: PreviewHost(step: -1))
        window.rootViewController = host
        window.isHidden = false
        defer {
            host.rootView = PreviewHost(step: -1)
            window.layoutIfNeeded()
            window.isHidden = true
            NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        }
        window.layoutIfNeeded()

        let createdBefore = WebPreview.webViewsCreated
        for step in 0..<6 {
            host.rootView = PreviewHost(step: step)
            host.view.setNeedsLayout()
            window.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(30))
        }
        host.rootView = PreviewHost(step: -1)
        host.view.setNeedsLayout()
        window.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(30))

        let created = WebPreview.webViewsCreated - createdBefore
        #expect(created >= 1)
        #expect(created <= WebPreview.maxIdlePerKind,
                "WebPreview created \(created) WKWebViews across 6 sequential previews (expected <= \(WebPreview.maxIdlePerKind))")
        #expect(WebPreview.idleWebViewCount <= WebPreview.maxIdlePerKind)
        #expect(WebPreview.idleWebViewCount >= 1, "dismantled WebPreview was not returned to the reuse pool")

        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        #expect(WebPreview.idleWebViewCount == 0,
                "memory warning did not drain \(WebPreview.idleWebViewCount) idle WebPreview WKWebViews")
    }
}
#endif
