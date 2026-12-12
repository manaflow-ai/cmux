import CmuxNextActions
@testable import CmuxNextPalette
import Testing

/// Lawrence, 2026-12-07: "cmd shift p docs should just take us to cmux.com/docs without weird search
/// stuff". cmux Documentation took a required `topic` since #15514, so the palette pushed a "Topic"
/// text page before it opened anything. The topic stays for `cmux settings documentation --topic`,
/// but it is optional: Return on the row runs the action at once, which opens cmux.com/next/docs.
@MainActor
@Suite
struct PaletteDocumentationOpensDirectlyTests {
    @Test func documentationRunsAtOnceWithNoTopicPage() throws {
        let descriptor = try #require(ActionCatalog.all.first { $0.id == "help.documentation" })
        #expect(descriptor.title == "cmux Documentation", "no ellipsis: the row asks for nothing more")
        let topic = try #require(descriptor.arguments.first { $0.name == "topic" })
        #expect(!topic.palettePrompts, "the palette never asks for a docs topic")
        let flow = PaletteArgumentFlow(registry: .standard(), descriptor: descriptor, targets: nil)
        var runs = false
        if case .perform = flow.effect(collected: ActionInvocation()) { runs = true }
        #expect(runs, "Return on cmux Documentation opens the docs, with no Topic step")
    }
}
