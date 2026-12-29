import AppKit
import CmuxNextDesign
import CmuxNextTestSupport
@testable import CmuxNextUpdater
import Observation
import Testing

@MainActor @Suite(.serialized, .closesItsWindows) struct UpdateSheetControllerCacheTests {
    @Test func skipsFittingSizeAcrossProgressFractionTicksAndInvalidatesOnLayoutChanges() {
        _ = NSApplication.shared
        let source = FakeUpdateSheetSource(content: UpdateSheetContent(
            symbol: "arrow.down.circle",
            title: "Downloading update",
            detail: "10 MB of 100 MB",
            progress: .fraction(0.1),
            buttons: [.cancel]
        ))
        let controller = UpdateSheetController(source: source)
        defer { controller.dismiss() }

        controller.present(in: nil)
        #expect(controller.isPresented)
        #expect(controller.fitMeasurementCount == 1)

        // Repeated progress-fraction ticks keep identical layout geometry and skip hosting.fittingSize.
        source.content?.progress = .fraction(0.45)
        controller.fit()
        source.content?.progress = .fraction(0.95)
        controller.fit()
        #expect(controller.fitMeasurementCount == 1)

        // Switching progress kind invalidates and re-measures.
        source.content?.progress = .indeterminate
        controller.fit()
        #expect(controller.fitMeasurementCount == 2)

        // Changing detail text invalidates and re-measures.
        source.content?.detail = "Installing downloaded update package..."
        controller.fit()
        #expect(controller.fitMeasurementCount == 3)

        // Changing chrome font size invalidates Typography.userScale and re-measures.
        let design = DesignSettings.shared
        let previous = design.overrides[.chromeFontSize]
        defer { design.setOverride(.chromeFontSize, previous) }
        design.setOverride(.chromeFontSize, (previous ?? Metrics.tokens.bodySize) + 2)
        controller.fit()
        #expect(controller.fitMeasurementCount == 4)

        // Dismiss clears cached key so a fresh presentation measures cleanly.
        controller.dismiss()
        controller.present(in: nil)
        #expect(controller.fitMeasurementCount == 5)
    }
}

@MainActor
@Observable
private final class FakeUpdateSheetSource: UpdateSheetSource {
    var content: UpdateSheetContent?

    init(content: UpdateSheetContent?) {
        self.content = content
    }

    func perform(_ button: UpdateSheetButton) {}
}
