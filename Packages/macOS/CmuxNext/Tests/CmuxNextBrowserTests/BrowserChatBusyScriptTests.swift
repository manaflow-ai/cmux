import AppKit
@testable import CmuxNextBrowser
import Foundation
import Testing
import WebKit

/// The busy mark on AI chat site tabs (CMUX-2267, ``BrowserChatBusyScript``): the script run for
/// real in a WebKit page on a chat site's address, as both engines install it, and the tab state it
/// drives.
@MainActor @Suite(.serialized, .timeLimit(.minutes(2))) struct BrowserChatBusyScriptTests {
    final class Reports: NSObject, WKScriptMessageHandler {
        var words: [String] = []
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if let word = message.body as? String { words.append(word) }
        }
    }

    private func load(at url: URL) async throws -> (WKWebView, Reports) {
        let configuration = WKWebViewConfiguration(), reports = Reports()
        let world = WKContentWorld.world(name: BrowserChatBusyScript.world)
        configuration.userContentController.addUserScript(WKUserScript(source: WebKitChatBusyHandler.script, injectionTime: .atDocumentStart,
                                                                       forMainFrameOnly: true, in: world))
        configuration.userContentController.add(reports, contentWorld: world, name: BrowserChatBusyScript.channel)
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), configuration: configuration)
        view.loadHTMLString("<html><body><main id='chat'><button id='send' aria-label='Send message'>Send</button></main></body></html>", baseURL: url)
        try await until("the page loaded") {
            (try? await view.evaluateJavaScript("document.readyState === 'complete' && !!document.getElementById('send')") as? Bool) == true
        }
        return (view, reports)
    }

    private func until(_ what: String, _ condition: () async -> Bool) async throws {
        for _ in 0..<400 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("timed out: \(what)")
    }

    private func showStop(_ view: WKWebView, _ shown: Bool) async throws {
        let script = shown
            // In a function of its own: a page that shows its Stop twice declares `b` twice.
            ? "(() => { const b = document.createElement('button'); b.id = 'stop'; b.setAttribute('aria-label', 'Stop response'); b.textContent = 'Stop'; document.getElementById('chat').append(b); return true })()"
            : "document.getElementById('stop')?.remove(); true"
        _ = try await view.evaluateJavaScript(script)
    }

    @Test func aChatSiteSaysWhileItAnswersAndWhenItEnded() async throws {
        let (view, reports) = try await load(at: URL(string: "https://claude.ai/chat/abc")!)
        try await showStop(view, true)
        try await until("answering") { reports.words == ["answering"] }
        try await showStop(view, false)
        let hidden = try await view.evaluateJavaScript("document.hidden") as? Bool ?? true
        // A page not on screen (this view is in no window) keeps the ended answer unseen.
        try await until("ended") { reports.words.count == 2 }
        #expect(reports.words == ["answering", hidden ? "unseen" : "idle"])
    }

    @Test func aStopControlThatBlinksBetweenStepsIsOneAnswer() async throws {
        let (view, reports) = try await load(at: URL(string: "https://chatgpt.com/c/1")!)
        try await showStop(view, true)
        try await until("answering") { reports.words == ["answering"] }
        try await showStop(view, false)
        try await Task.sleep(for: .milliseconds(400))
        try await showStop(view, true)
        try await Task.sleep(for: .milliseconds(BrowserChatBusyScript.settleMilliseconds + 400))
        #expect(reports.words == ["answering"], "gone for less than the settle time: no end")
    }

    /// A Stop control that is no answer's (voice mode, screen sharing) never marks the tab; a Stop button
    /// a class hides ends the answer without a node leaving the page.
    @Test func onlyAnAnswersStopCountsAndHidingItEndsTheAnswer() async throws {
        let (view, reports) = try await load(at: URL(string: "https://chatgpt.com/c/2")!)
        _ = try await view.evaluateJavaScript("""
            const s = document.createElement('button'); s.setAttribute('aria-label', 'Stop sharing'); s.textContent = 'Stop sharing';
            document.getElementById('chat').append(s);
            const st = document.createElement('style'); st.textContent = '.gone { display: none; }'; document.head.append(st); true
            """)
        try await Task.sleep(for: .milliseconds(BrowserChatBusyScript.checkMilliseconds + 400))
        #expect(reports.words.isEmpty, "Stop sharing is no answer")
        try await showStop(view, true)
        try await until("answering") { reports.words == ["answering"] }
        _ = try await view.evaluateJavaScript("document.getElementById('stop').classList.add('gone'); true")
        try await until("ended") { reports.words.count == 2 }
    }

    @Test func anyOtherSiteIsNeverMarked() async throws {
        let (view, reports) = try await load(at: URL(string: "https://example.com/")!)
        try await showStop(view, true)
        try await Task.sleep(for: .milliseconds(BrowserChatBusyScript.checkMilliseconds + 400))
        #expect(reports.words.isEmpty)
    }

    @Test func theTabStateFollowsTheReportsAndANewPageStartsIdle() {
        var machine = BrowserTabStateMachine()
        machine.apply(.chatAnswerChanged(.answering))
        #expect(machine.state.chatAnswer == .answering)
        machine.apply(.started(BrowserNavigationID(rawValue: 1), url: URL(string: "https://claude.ai/new")))
        #expect(machine.state.chatAnswer == .idle, "a new document has no answer running")
        #expect(BrowserChatAnswer(payload: "unseen") == .unseen)
        #expect(BrowserChatAnswer(payload: "<script>") == nil, "only the three words count")
    }

    @Test func chromiumInstallsItInItsOwnWorldOnTheMainFrame() {
        let scripts = CEFDocumentScripts(post: .pageChannel).all
        #expect(scripts.contains { $0.world == BrowserChatBusyScript.world && !$0.allFrames && $0.source.contains("cmuxPost('cmuxChatBusy', state)") })
        #expect(CEFPageMessage(channel: BrowserChatBusyScript.channel, payload: "answering", mainFrame: false) == nil, "main frame only")
    }
}
