import AppKit
@testable import CmuxNextHome
import MessagesLabHome
import Testing

@MainActor @Suite struct HomeLinkPreviewCardViewCacheTests {
    @Test func skipsIdenticalConfigureBodyAndCachesResolvedColors() {
        let card = HomeLinkPreviewCardView()
        card.resolveSymbol = { _ in NSImage(size: NSSize(width: 14, height: 14)) }
        var bodyConfigures = 0
        var colorApplies = 0
        card.onConfigureBody = { bodyConfigures += 1 }
        card.onApplyColors = { colorApplies += 1 }
        card.appearance = NSAppearance(named: .aqua)

        let preview = HomeLinkPreview(kind: .terminal, title: "Build", place: "~/cmux", status: "Open",
                                      statusTone: .success, lines: ["ok"], monospaced: true)
        card.configure(preview)
        #expect(bodyConfigures == 1)
        let afterFirst = colorApplies

        card.configure(preview)
        #expect(bodyConfigures == 1)
        #expect(colorApplies == afterFirst)

        card.appearance = NSAppearance(named: .darkAqua)
        card.applyColors()
        #expect(colorApplies > afterFirst)

        let updated = HomeLinkPreview(kind: .terminal, title: "Build 2", place: "~/cmux", status: "Closed",
                                      statusTone: .danger, lines: ["fail"], monospaced: true)
        card.configure(updated)
        #expect(bodyConfigures == 2)
    }
}
