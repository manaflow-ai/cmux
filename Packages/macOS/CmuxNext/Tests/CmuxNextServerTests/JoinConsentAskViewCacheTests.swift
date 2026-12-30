import AppKit
@testable import CmuxNextServer
import Testing

@MainActor
@Suite(.serialized)
struct JoinConsentAskViewCacheTests {
    @Test func rebuildSkipsRedrawWhenSpecMatchesAndRedrawsOnErrorChange() {
        let model = JoinConsentModel(services: JoinConsentServices(
            status: { nil },
            enabled: { true },
            askShown: { false },
            markAskShown: {}
        ))
        let accepted = model.refused(JoinConsentRefusal(requester: "vm-1", surface: .screen))
        #expect(accepted)

        let view = JoinConsentAskView(model: model)
        #expect(view.drawCount == 1)
        #expect(view.enabledWriteCount == 1)

        // Repeat rebuild with unchanged ask and writing state skips card teardown/redraw.
        view.rebuild()
        #expect(view.drawCount == 1)
        #expect(view.enabledWriteCount == 1)

        // Setting askError changes the CmuxDialogSpec and triggers one redraw.
        model.allowRefused(why: "a key press on Allow")
        view.rebuild()
        #expect(view.drawCount == 2)
        view.rebuild()
        #expect(view.drawCount == 2)
    }
}
