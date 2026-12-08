@testable import CmuxNextDaemon
@testable import CmuxNextHomeEngine
import Foundation
import Testing

/// A set shows what the brain saved: the brain writes engine.json before it answers, so the card
/// reads the files after the answer. Read before, picking OpenCode showed "Default (OpenCode)" with
/// the old model and effort until the card was opened again.
@Suite struct HomeChiefEngineSetSnapshotTests {
    @Test func aSetShowsTheFilesTheBrainWroteBeforeItAnswered() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let engine = home.appendingPathComponent("optchat/engine.json")
        try FileManager.default.createDirectory(at: engine.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try Data(#"{"harness": "claude", "model": "claude-opus-5-5", "effort": "high"}"#.utf8).write(to: engine)
        let report = try JSONDecoder().decode(ChiefEngineReport.self, from: Data(#"""
        {"engine": {"harness": "opencode"}, "choice": {"harness": "opencode"}}
        """#.utf8))
        let snapshot = try await HomeChiefLocalEngine.applied(HomeChiefFiles(muxHome: home)) {
            () async throws(HomeChiefEngineError) -> ChiefEngineReport in
            // The brain saves the pick, then answers.
            try? Data(#"{"harness": "opencode"}"#.utf8).write(to: engine)
            return report
        }
        #expect(snapshot.harness == "opencode")
        #expect(snapshot.model == nil)
        #expect(snapshot.effort == nil)
        #expect(snapshot.effective?.harness == "opencode")
    }
}
