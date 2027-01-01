import AppKit
@testable import CmuxNextAgentPane
import Testing

@MainActor @Suite struct SessionInfoWaveViewCacheTests {
    @Test func waveViewReusesDotPathAndPreservesUpdatedFillColorAcrossLayouts() throws {
        let wave = AgentPaneSessionInfoModel.Wave(index: 0, periodMs: 1200, stepMs: 150)
        let view = SessionInfoWaveView(wave: wave, color: .systemBlue)
        view.frame = NSRect(x: 0, y: 0, width: 20, height: 14)
        view.layout()
        let initialPath = try #require(view.dot.path)

        let updatedColor = NSColor.systemGreen
        view.update(wave: wave, color: updatedColor)
        view.layout()

        #expect(view.dot.path === initialPath)
        #expect(view.dot.fillColor == updatedColor.cgColor)
    }
}
