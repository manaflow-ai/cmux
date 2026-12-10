#if os(iOS)
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// At the largest text size (AX5) the I35 audit found names cut to a few letters: a tool row's
/// file name read "Li…ft" for LinkDialer.swift and queued messages "Then ru…". They wrap now.
@MainActor
@Suite struct ChatLargeTextWrapTests {
    final class Silent: AgentSessionSource {
        let summary = AgentSessionSummary(id: "s", name: "S", harness: "claude", agentName: "Claude", cwd: "~", workspaceTitle: "w", macName: "m")
        func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { _ in } }
        func send(_ intent: AgentClientIntent) {}
    }

    /// The view's height at an iPhone 16e's column width, as the chat's dock measures it.
    private func height(_ view: some View, _ size: DynamicTypeSize, width: CGFloat = 390) -> CGFloat {
        let host = UIHostingController(rootView: view.dynamicTypeSize(size))
        return host.sizeThatFits(in: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)).height
    }

    @Test func aQueuedMessageWrapsAtAccessibilitySizes() {
        let store = AgentChatStore(source: Silent())
        store.apply(.queued(text: "And open a PR with the numbers from the handoff test.", promptId: "q1", position: 1))
        let queue = QueuedPromptsView(store: store, text: .constant(""))
        let standard = height(queue, .large)
        let largest = height(queue, .accessibility5)
        // One 40 pt capsule at the standard size, as before.
        #expect(abs(standard - 40) < 0.5, "the queued row is \(standard) pt at the standard size")
        // More than one line at AX5: the row grows instead of cutting the message.
        #expect(largest > 100, "the queued row is \(largest) pt at AX5")
    }

    @Test func aToolRowsFileNameWrapsAtAccessibilitySizes() {
        let short = ToolRowView(call: ACPToolCall(id: "r1", title: "Read a", kind: .read, status: .completed, locations: [.init(path: "a")]))
        let long = ToolRowView(call: ACPToolCall(id: "r2", title: "Read LinkDialer.swift", kind: .read, status: .completed,
                                                 locations: [.init(path: "cmux-next-ios/Sources/LinkDialer.swift")]))
        // Standard size: one line each, whatever the name's length.
        #expect(abs(height(short, .large, width: 358) - height(long, .large, width: 358)) < 0.5)
        // AX5: the name goes under the verb and wraps rather than being cut to "Li…ft".
        let shortAX5 = height(short, .accessibility5, width: 358)
        let longAX5 = height(long, .accessibility5, width: 358)
        #expect(longAX5 > shortAX5 + 20, "LinkDialer.swift's row is \(longAX5) pt, a one-letter name's \(shortAX5) pt")
    }
}
#endif
