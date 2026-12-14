import Foundation
public import WebKit

/// A web update reloads a chat in sight under a picture of itself (the agent pane's reload cover). Leo, 2026-12-08:
/// "are there other casees where it'd reload the chat? we basically never want that". That reload was a bare
/// `reload()`: the page never handed its state over, so its caret, focus, scroll and unsent attachments did not
/// come back (only the draft, kept by acpmux). Here the page hands its state over first, the way an uncovered swap
/// does (``WebViewSwap/reload(_:)``), and the new document puts it back before it reports a frame (swapHandoff.ts).
@MainActor
enum CoveredReloadHandOff {
    /// How long the reload waits for the page's answer (the uncovered swap waits as long): a busy or hung page
    /// reloads all the same, as it did before the hand-off.
    static let limit: Duration = .milliseconds(400)

    /// Asks `webView`'s page to hand its state over, then reloads it.
    static func reload(_ webView: WKWebView) {
        // task-owner: one hand-off per covered reload; it ends with the page's answer or `limit`.
        Task { [weak webView] in
            guard let webView else { return }
            await handOver(webView)
            webView.reload()
        }
    }

    /// Returns once the page answered the hand-off or `limit` passed, whichever is first.
    private static func handOver(_ webView: WKWebView) async {
        let answered = Answer()
        // task-owner: the page's answer; WebKit ends it with the page's reply or its process.
        Task {
            _ = try? await webView.callAsyncJavaScript(PageWebView.swapPrepareScript, arguments: [:], contentWorld: .page)
            answered.done = true
        }
        let deadline = ContinuousClock.now + limit
        while !answered.done, ContinuousClock.now < deadline {
            // wakeup-allow: a bounded poll of one hand-off, never past `limit`.
            try? await Task.sleep(for: .milliseconds(16))
        }
    }

    /// Whether the page answered.
    private final class Answer {
        var done = false
    }
}
