#if os(iOS)
import CoreGraphics
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// I17: the new-chat prompt never draws under the composer. It shows only when it fits whole
/// between the header and the composer (Aziz's screenshot: a card under the composer and its
/// Paste/AutoFill menu with the keyboard up).
struct ChatEmptyStateFitTests {
    @Test func thePromptShowsWhenItFitsWithItsMarginsAndNotOtherwise() {
        let m = ChatEmptyStateFit.margin
        #expect(ChatEmptyStateFit.fits(content: 140, open: 400))
        #expect(ChatEmptyStateFit.fits(content: 140, open: 140 + 2 * m))
        #expect(!ChatEmptyStateFit.fits(content: 140, open: 140 + 2 * m - 1))
        // Keyboard up on an iPhone 16e at the largest text size: the prompt is taller than the gap.
        #expect(!ChatEmptyStateFit.fits(content: 260, open: 180))
        // Not measured yet: nothing to show.
        #expect(!ChatEmptyStateFit.fits(content: 0, open: 400))
    }

    /// A chat no one sent a message in yet.
    @MainActor
    final class NewChat: AgentSessionSource {
        let summary = AgentSessionSummary(id: "s1", name: "New chat", harness: "", agentName: "Agent", cwd: "/Users/me/app",
                                          workspaceTitle: "Browser Dogfood", macName: "MacBook Pro")
        func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { _ in } }
        func send(_ intent: AgentClientIntent) {}
    }

    /// I51 (Aziz, 2026-12-03, of the circled terminal mark): "remove this terminal icon from agent
    /// gui as it doesn't fit here". Redundant-UI audit chat-09: no "<workspace> on <Mac>" line either,
    /// as the top bar already names the agent and the workspace. The prompt is its question alone,
    /// whatever the agent: as tall as that one line, with no glyph above and no line under it.
    @MainActor
    @Test func thePromptIsItsQuestionAlone() {
        let store = AgentChatStore(source: NewChat())
        #expect(store.isNewChat)
        #expect(AgentChatEmptyState.prompt("Agent") == "What should Agent do?")
        let width = CGSize(width: 362, height: CGFloat.greatestFiniteMagnitude)
        let prompt = UIHostingController(rootView: AgentChatEmptyState(store: store)).sizeThatFits(in: width)
        let question = UIHostingController(rootView: Text(verbatim: "What should Agent do?")
            .font(.title3.weight(.semibold)).multilineTextAlignment(.center)).sizeThatFits(in: width)
        #expect(question.height > 0)
        #expect(prompt.height == question.height,
                "the question alone (\(question.height) pt), not \(prompt.height) pt with a workspace line or a glyph")
    }
}
#endif
