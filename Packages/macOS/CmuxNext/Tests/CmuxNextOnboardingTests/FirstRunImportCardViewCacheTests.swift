import AppKit
import CmuxNextBrowserImport
@testable import CmuxNextOnboarding
import Testing

@Suite("FirstRunImportCardView cache")
@MainActor
struct FirstRunImportCardViewCacheTests {
    @Test func skipsIdenticalRenderAndRepairsControlDrift() {
        let plan = FirstRunImportPlan(
            browser: .chrome,
            sourceProfile: "Chrome · Work",
            profiles: [FirstRunImportPlan.Profile(id: "p1", name: "Work")],
            mirrorOn: true
        )
        let card = FirstRunImportCardView(plan: plan, icon: nil)
        var renders = 0
        card.onRenderState = { renders += 1 }

        card.render()
        card.render()
        #expect(renders == 0)

        let mirrorSwitch = findSwitch(in: card)
        #expect(mirrorSwitch != nil)
        mirrorSwitch?.state = .off

        card.render()
        #expect(renders == 1)
        #expect(mirrorSwitch?.state == .on)

        card.render()
        #expect(renders == 1)
    }

    private func findSwitch(in root: NSView) -> NSSwitch? {
        if let control = root as? NSSwitch { return control }
        for child in root.subviews {
            if let found = findSwitch(in: child) { return found }
        }
        return nil
    }
}
