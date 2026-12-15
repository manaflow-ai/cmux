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
    /// gui as it doesn't fit here". The prompt is its title and subtitle and nothing above them,
    /// whatever the agent: as tall as the two lines alone.
    @MainActor
    @Test func thePromptIsItsTitleAndSubtitleWithNoGlyphAbove() {
        let store = AgentChatStore(source: NewChat())
        #expect(store.isNewChat)
        let width = CGSize(width: 362, height: CGFloat.greatestFiniteMagnitude)
        let prompt = UIHostingController(rootView: AgentChatEmptyState(store: store)).sizeThatFits(in: width)
        let words = UIHostingController(rootView: VStack(spacing: 12) {
            Text(verbatim: "What should Agent do?").font(.title3.weight(.semibold))
            Text(verbatim: "Browser Dogfood on MacBook Pro").font(.subheadline)
        }.multilineTextAlignment(.center)).sizeThatFits(in: width)
        #expect(words.height > 0)
        #expect(prompt.height == words.height, "the title and subtitle alone (\(words.height) pt), not \(prompt.height) pt with a glyph above")
    }
}
#endif
