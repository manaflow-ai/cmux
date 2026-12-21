import CmuxNextSettings
@testable import CmuxNextAgentPane
import Foundation
import Testing

#if DEBUG || CMUX_BENCH_HOOKS
/// A seed reads its chat's kept tail from the file at once, not queued behind the launch's prewarm on the tail disk's
/// utility queue (cmux23 cold launch: that read held the cover 211 of its 283 ms while React drew its copy).
@Suite("Metal transcript kept tail")
struct AgentPaneMetalTailTests {
    @Test func aSeedReadsTheKeptTailsFileAtOnce() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "metal-tail-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "tail.json"), broken = folder.appending(path: "broken.json")
        let tail: [String: Any] = ["events": [["seq": 1, "kind": "user_message", "msg": ["text": "Hello"]]],
                                   "summary": ["harness": "claude"]]
        try JSONSerialization.data(withJSONObject: tail).write(to: file)
        try Data("{\"events\":[".utf8).write(to: broken)

        let kept = await AgentPaneMetalSide.keptTail("chat", file: file)
        #expect(kept.how == "tail file")
        guard case .object(let fields)? = kept.tail, case .array(let events)? = fields["events"] else {
            Issue.record("no tail read")
            return
        }
        #expect(events.count == 1)
        // A file that does not read whole is left for the tail disk's own read, and never removed here.
        #expect(await AgentPaneMetalSide.fileTail(broken) == nil)
        #expect(FileManager.default.fileExists(atPath: broken.path))
    }
}
#endif
