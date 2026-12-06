import CmuxMobileFFI
import Foundation
import Testing

/// Replays schemas/home-chat/fixtures.json through the generated `homeJson` binding and the Rust
/// library in the xcframework: what a phone's Home asks for a thought's headline and the Chiefs that
/// answer a message.
struct HomeChatFixtureTests {
    typealias JSON = [String: Any]

    static let root: JSON = {
        var directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let relative = "schemas/home-chat/fixtures.json"
        while !FileManager.default.fileExists(atPath: directory.appendingPathComponent(relative).path) {
            let parent = directory.deletingLastPathComponent()
            guard parent.path != directory.path else { return [:] }
            directory = parent
        }
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(relative)),
              let root = try? JSONSerialization.jsonObject(with: data) as? JSON
        else { return [:] }
        return root
    }()

    static func ask(_ op: String, _ request: Any) throws -> JSON {
        let body = String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self)
        let answer = try homeJson(operation: op, request: body)
        return try JSONSerialization.jsonObject(with: Data(answer.utf8)) as? JSON ?? [:]
    }

    @Test func thoughtHeadlines() throws {
        let cases = Self.root["thoughtHeadline"] as? [JSON] ?? []
        #expect(cases.count > 20)
        for item in cases {
            let reply = try Self.ask("chat.thoughtHeadline", ["text": item["text"] as? String ?? ""])
            #expect(reply["headline"] as? String == item["headline"] as? String, "\(item["name"] ?? "")")
        }
    }

    @Test func chiefResponders() throws {
        let cases = Self.root["chiefResponders"] as? [JSON] ?? []
        #expect(cases.count > 10)
        for item in cases {
            let reply = try Self.ask("chat.chiefResponders", item["request"] ?? [:])
            #expect(reply["responders"] as? [String] == item["responders"] as? [String], "\(item["name"] ?? "")")
        }
    }

    @Test func unknownOpsThrow() {
        #expect(throws: HomeJsonError.self) { try homeJson(operation: "chat.nope", request: "{}") }
    }
}
