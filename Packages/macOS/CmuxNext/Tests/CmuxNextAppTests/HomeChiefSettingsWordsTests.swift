import AppKit
@testable import CmuxNextDaemon
@testable import CmuxNextHomeEngine
import Testing

/// The Chief Settings card in words a person reads: effort levels by name, not the brain's ids
/// ("xhigh"); counts with their plural ("1 tool call"); and no Diagnostics control in the V3 card.
@MainActor @Suite struct HomeChiefSettingsWordsTests {
    @Test func effortLevelsShowByName() {
        var snapshot = HomeChiefSnapshot(harness: nil, model: nil, effort: nil, avatar: nil, turns: [])
        snapshot.efforts = ["minimal", "low", "medium", "high", "xhigh", "max", "turbo"]
        snapshot.effective = ChiefEngineReport.Engine(harness: "claude", model: nil, effort: "xhigh")
        let titles = HomeChiefEngineTitles(snapshot)
        #expect(titles.efforts.map(\.value) == snapshot.efforts)
        // An effort the app does not know shows as the brain names it.
        #expect(titles.efforts.map(\.title) == ["Minimal", "Low", "Medium", "High", "Extra High", "Max", "turbo"])
        #expect(titles.defaultEffort == String(format: HomeEngineStrings.defaultNamedFormat, "Extra High"))
    }

    @Test func theLastTurnCountsInTheirPlural() throws {
        let one = try #require(HomeEngineTurn(line: #"{"ev":"turn.end","harness":"claude","ms":1500,"tools":1,"tool_errors":1}"#))
        #expect(HomeEngineStrings.lastTurn(one).contains("1 tool call (1 failed)"))
        let many = try #require(HomeEngineTurn(line: #"{"ev":"turn.end","harness":"claude","ms":1500,"tools":3,"tool_errors":0}"#))
        #expect(HomeEngineStrings.lastTurn(many).contains("3 tool calls (0 failed)"))
    }

    /// The V3 minimal control card (cmux#77080) cut Diagnostics from the popover.
    /// VoiceOver and Tab find no Diagnostics element, while they still find the card's own controls.
    @Test func thePopoverHasNoDiagnosticsControl() {
        let home = FileManager.default.temporaryDirectory
        // This Mac's brain with no daemon connected: it reads the files and sets nothing.
        let view = HomeChiefSettingsView(muxHome: home, source: HomeChiefLocalEngine(files: HomeChiefFiles(muxHome: home), connection: { nil }))
        // The tree as VoiceOver walks it: a button is never an element itself, its cell is, so a
        // walk of views' isAccessibilityElement() finds nothing.
        let nodes = AccessibilityAudit().nodes(under: view)
        #expect(nodes.contains { $0.label == HomeEngineStrings.harness }, "the walk reaches the card's controls")
        #expect(nodes.filter { $0.label == HomeEngineStrings.diagnostics }.isEmpty)
        #expect(!view.showsDiagnostics)
        #expect(view.diagnosticsToggle.superview == nil)
    }
}
