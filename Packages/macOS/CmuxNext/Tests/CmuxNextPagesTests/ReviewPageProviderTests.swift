import CmuxNextPages
import CmuxNextSettings
import Foundation
import Testing

/// The request lines a provider sent; `send` runs off the main actor.
nonisolated final class ReviewSentLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [JSONValue] = []
    var all: [JSONValue] { lock.withLock { lines } }
    func add(_ data: Data) { lock.withLock { lines.append((try? JSONValue.parse(data)) ?? .null) } }
}

/// The Review inbox page's ops reach the local acpmux as `_acpmux/review/*`, each param checked first;
/// an act always says it came from the app, and a daemon refusal reaches the page in its own words.
@MainActor
struct ReviewPageProviderTests {
    static let context = PageCallContext(page: PageDescriptor.review.id)

    static func provider(_ sent: ReviewSentLines, reply: String = #"{"jsonrpc":"2.0","id":1,"result":{"ok":true,"line":"done"}}"#) -> ReviewPageProvider {
        ReviewPageProvider { line, _ in
            sent.add(line)
            return Data(reply.utf8)
        }
    }

    @Test func inboxRelaysItsParams() async throws {
        let sent = ReviewSentLines()
        let params: JSONValue = ["repo": "manaflow-ai/cmux", "base": "feat-cmux-next", "prs": [83873, 83793], "freshSecs": 30]
        _ = try await Self.provider(sent).call("cmux.review.inbox", params: params, context: Self.context)
        let line = try #require(sent.all.first)
        #expect(line["method"] == "_acpmux/review/inbox")
        #expect(line["params"]?["prs"] == [83873, 83793])
        #expect(line["params"]?["base"] == "feat-cmux-next")
    }

    @Test func actSaysItCameFromTheAppAndKeepsTheHead() async throws {
        let sent = ReviewSentLines()
        let head = String(repeating: "a", count: 40)
        let params: JSONValue = ["pr": 83015, "action": "ship", "head": .string(head), "via": "cli"]
        let reply = try await Self.provider(sent).call("cmux.review.act", params: params, context: Self.context)
        #expect(reply["ok"] == true)
        let line = try #require(sent.all.first)
        #expect(line["method"] == "_acpmux/review/act")
        #expect(line["params"]?["via"] == "app")
        #expect(line["params"]?["head"] == .string(head))
    }

    @Test func badParamsNeverReachAcpmux() async throws {
        let sent = ReviewSentLines()
        let provider = Self.provider(sent)
        for (op, params) in [
            ("cmux.review.act", ["pr": 5, "action": "merge"] as JSONValue),
            ("cmux.review.act", ["action": "ship"] as JSONValue),
            ("cmux.review.inbox", ["prs": ["x"]] as JSONValue),
            ("cmux.review.media", ["url": "file:///etc/passwd"] as JSONValue),
            ("cmux.review.delete", [:] as JSONValue),
        ] {
            await #expect(throws: PageError.self) { try await provider.call(op, params: params, context: Self.context) }
        }
        #expect(sent.all.isEmpty)
    }

    @Test func aDaemonRefusalIsShownInItsWords() async throws {
        let sent = ReviewSentLines()
        let provider = Self.provider(sent, reply: #"{"jsonrpc":"2.0","id":1,"error":{"code":-32602,"message":"head must be the full 40-character head the card showed"}}"#)
        let error = await #expect(throws: PageError.self) {
            try await provider.call("cmux.review.act", params: ["pr": 5, "action": "ship"], context: Self.context)
        }
        #expect(error?.code == "cmux.review.failed")
        #expect(error?.message == "head must be the full 40-character head the card showed")
    }

    @Test func noAcpmuxAnswersUnavailable() async throws {
        let provider = ReviewPageProvider { _, _ in nil }
        let error = await #expect(throws: PageError.self) {
            try await provider.call("cmux.review.inbox", params: [:], context: Self.context)
        }
        #expect(error?.code == "cmux.review.unavailable")
    }
}
