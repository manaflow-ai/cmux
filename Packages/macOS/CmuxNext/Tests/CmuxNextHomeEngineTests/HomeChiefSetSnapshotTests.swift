import CmuxNextDaemon
@testable import CmuxNextHomeEngine
import Foundation
import Testing

/// A pick's result is the engine the brain saved. The files were read before the write was sent, so the
/// popover showed the harness the pick replaced, with the new harness's models and efforts.
@Suite struct HomeChiefSetSnapshotTests {
    @Test func theFilesAreReadAfterTheWrite() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("chief-set-\(UUID().uuidString)")
        let optchat = home.appendingPathComponent("optchat")
        try FileManager.default.createDirectory(at: optchat, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let engine = optchat.appendingPathComponent("engine.json")
        try Data(#"{"harness":"antigravity"}"#.utf8).write(to: engine)
        let report = try JSONDecoder().decode(ChiefEngineReport.self, from: Data(#"{"engine":{"harness":"claude"},"choice":{"harness":"claude"}}"#.utf8))
        let files = HomeChiefFiles(muxHome: home)
        // The brain saves engine.json, then answers.
        let shown = try await files.snapshot { () async throws(HomeChiefEngineError) -> ChiefEngineReport in
            try? Data(#"{"harness":"claude"}"#.utf8).write(to: engine)
            return report
        }
        #expect(shown.harness == "claude")
        #expect(shown.effective?.harness == "claude")
    }
}
