import AppKit
@testable import CmuxNextTabs
import Testing

@MainActor @Suite("AgentPresenceTagView label metrics cache")
struct AgentPresenceTagMetricsCacheTests {
    @Test("reuses cached label metrics across fittingSize and layout and invalidates on summary change")
    func cachesLabelMetricsAcrossFittingAndLayout() throws {
        let tag = AgentPresenceTagView(frame: .zero)
        tag.configure(TabPresence(colorKey: "s1", summary: "Codex · Running tests"))
        let fitted = tag.fittingSize(maxWidth: 400)
        let firstCache = try #require(tag.cachedLabelSize)

        tag.frame = NSRect(origin: .zero, size: fitted)
        tag.layoutSubtreeIfNeeded()
        #expect(tag.cachedLabelSize?.key == firstCache.key)
        #expect(tag.cachedLabelSize?.size == firstCache.size)

        tag.configure(TabPresence(colorKey: "s1", summary: "Codex · Editing Package.swift"))
        _ = tag.fittingSize(maxWidth: 400)
        let updatedCache = try #require(tag.cachedLabelSize)
        #expect(updatedCache.key != firstCache.key)
    }
}
