#if os(iOS)
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// The jump-to-bottom circle is its arrow alone, also while the agent works (Aziz, 2026-12-04:
/// "Jump to bottom buttons should never have these spinners as they're redundant"). The running
/// turn's own working row already draws the agent at work; a spinner badge on the circle said it
/// twice. The pushed chat is laid out as the app shows it (`AgentChatTranscript`, its jump circle
/// and bottom stack), a turn running, then read from the top so the circle shows.
@MainActor @Suite(.serialized) struct JumpButtonBareTests {
    /// 30 finished turns, then a turn the agent is still working on (no token yet: the working row).
    static func runningChat() -> AgentChatStore {
        let store = AgentChatStore(source: SmoothChatTests.Silent())
        store.nextFrame = nil
        store.apply(.batch((0 ..< 30).flatMap { SmoothChatTests.turn($0) } + [
            .userMessage(text: "one more pass", promptId: "p30", turnId: "t30", attachments: [], at: SmoothChatTests.at),
            .turnStarted(turnId: "t30", at: SmoothChatTests.at),
        ]))
        return store
    }

    /// Every spinner view under `view` (`CmuxSpinnerView`, what `CmuxSpinner` hosts in SwiftUI).
    static func spinners(in view: UIView) -> [UIView] {
        let own = String(describing: type(of: view)).contains("CmuxSpinnerView") ? [view] : []
        return own + view.subviews.flatMap { spinners(in: $0) }
    }

    static func find<T: UIView>(_ type: T.Type, in view: UIView) -> T? {
        if let match = view as? T { return match }
        for sub in view.subviews { if let match = find(type, in: sub) { return match } }
        return nil
    }

    /// Lays the window out once a display frame, up to `seconds`, until `done`.
    static func frames(_ window: UIWindow, seconds: Double, until done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, !done() {
            try? await Task.sleep(for: .milliseconds(16)) // test: one display frame of layout
            window.layoutIfNeeded()
        }
    }

    @Test func theJumpCircleDrawsNoSpinnerWhileTheAgentWorks() async throws {
        let store = Self.runningChat()
        try #require(store.isRunning, "the last turn is running")
        let surface = AgentChatSurface()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874)) // iPhone 17 Pro
        defer { window.isHidden = true }
        let host = UIHostingController(rootView: AgentChatTranscript(store: store, surface: surface, placement: .owned))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()

        var list: ChatTranscriptCollectionView?
        await Self.frames(window, seconds: 10) {
            list = Self.find(ChatTranscriptCollectionView.self, in: window)
            return (list?.contentSize.height ?? 0) > 3 * window.bounds.height
        }
        let transcript = try #require(list, "the transcript laid out")
        let controller = try #require(host.children.lazy.compactMap { $0 as? ChatTranscriptController }.first
            ?? Self.controller(in: host), "the transcript's controller")

        // Control: at the newest turn the working row draws the agent at work, so the probe sees a
        // spinner where one is meant to be.
        await Self.frames(window, seconds: 10) { !Self.spinners(in: transcript).isEmpty }
        #expect(!Self.spinners(in: transcript).isEmpty, "the running turn's working row draws its spinner")

        // Read back from the top: the jump circle shows.
        controller.scrollTranscript(toTop: true, animated: false)
        await Self.frames(window, seconds: 10) { surface.showJump }
        try #require(surface.showJump, "scrolled up from a running turn, the jump circle shows")
        await Self.frames(window, seconds: 0.5) { false }

        // The circle's host (`ChatTranscriptController.jumpHostSize`, a direct subview of the
        // controller's view): its arrow and nothing else.
        let side = ChatTranscriptController.jumpHostSize
        let jumpHosts = controller.view.subviews.filter { $0.bounds.size == CGSize(width: side, height: side) }
        try #require(jumpHosts.count == 1, "one jump circle host, found \(jumpHosts.count)")
        #expect(Self.spinners(in: jumpHosts[0]).isEmpty, "the jump circle draws no spinner while the agent works")
        // Nor anywhere else outside the transcript's rows (the bottom stack has none either).
        let outside = Self.spinners(in: controller.view).filter { !$0.isDescendant(of: transcript) }
        #expect(outside.isEmpty, "\(outside.count) spinner(s) outside the transcript's rows")
    }

    /// The controller under `root` (the transcript's representable adds it as a child).
    static func controller(in root: UIViewController) -> ChatTranscriptController? {
        for child in root.children {
            if let match = child as? ChatTranscriptController { return match }
            if let match = controller(in: child) { return match }
        }
        return nil
    }
}
#endif
