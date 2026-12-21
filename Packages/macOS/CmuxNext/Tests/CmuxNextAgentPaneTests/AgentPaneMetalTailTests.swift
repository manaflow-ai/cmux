import CmuxMetalTranscriptCore
import CmuxNextSettings
@testable import CmuxNextAgentPane
import Foundation
import Testing

#if DEBUG || CMUX_BENCH_HOOKS
/// A seed reads its chat's kept tail from the file at once, not queued behind the launch's prewarm on the tail disk's
/// utility queue (cmux23 cold launch: that read held the cover 211 of its 283 ms while React drew its copy), and parses
/// it once into the feed's page (verify on 558bb23: decoding and re-encoding it held the cover 215-255 ms).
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
        #expect(kept.how.hasPrefix("tail file (start "))
        // The page of records the feed takes, parsed once off the main thread, with the chat's harness.
        let batch = try #require(kept.batch)
        #expect(batch.harness == "claude")
        let page = try #require(JSONSerialization.jsonObject(with: Data(batch.frame.utf8)) as? [String: Any])
        let events = try #require((page["result"] as? [String: Any])?["events"] as? [[String: Any]])
        #expect(events.count == 1)
        #expect((events.first?["msg"] as? [String: Any])?["text"] as? String == "Hello")
        // A file that does not read whole is left for the tail disk's own read, and never removed here.
        #expect(await AgentPaneMetalSide.fileTail(broken) == nil)
        #expect(FileManager.default.fileExists(atPath: broken.path))
    }

    /// The tail is handed to the feed off the main thread (cmux23 on 5794fc8: the seed's task waited 220 ms for the
    /// busy main thread while the read took under a millisecond); one for a chat seeded over since is dropped.
    @Test(.timeLimit(.minutes(1)))
    func aKeptTailGoesToTheFeedOnlyForTheChatItExpects() async throws {
        let (texts, sink) = AsyncStream.makeStream(of: String.self)
        let feed = AgentPaneMetalFeed { change, _ in
            guard case .reset(let items, _) = change else { return }
            sink.yield(items.first.map { String(decoding: $0.text, as: UTF8.self) } ?? "")
        }
        func page(_ text: String) throws -> String {
            try #require(AgentPaneMetalSide.tailBatch(["events": [
                ["seq": 1, "dir": "mux", "kind": "user_message", "at": 1000.0, "msg": ["text": text]],
            ]])).frame
        }
        feed.expect("a")
        feed.expect("b")
        feed.seed(try page("From a"), session: "a", harness: nil)
        feed.seed(try page("From b"), session: "b", harness: nil)
        var first: String?
        for await text in texts { first = text; break }
        #expect(first == "From b")
    }
}
#endif
