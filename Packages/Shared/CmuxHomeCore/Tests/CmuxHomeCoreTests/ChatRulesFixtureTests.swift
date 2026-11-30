import Foundation
import Testing
@testable import CmuxHomeCore

/// schemas/home-chat/fixtures.json through ``HomeChatRules``: the Swift requests the Mac and the phones
/// send reach cmux-home-rules' `chat` area in the shape its own fixture tests replay
/// (plans/cmux-next/mobile-rust-core.md, slice 2).
@Suite struct ChatRulesFixtureTests {
    /// The Rust rules over `cmux-home-rules-call`.
    let rules = HomeChatRules.process()
    struct Fixtures: Decodable {
        struct Headline: Decodable { var name: String; var text: String; var headline: String? }
        struct Request: Decodable {
            var policy: ChiefReplyPolicy
            var participants: [Participant]
            var author: ParticipantID
            var mentioned: [ParticipantID]?
            var repliedTo: ParticipantID?
        }
        struct Responders: Decodable { var name: String; var request: Request; var responders: [ParticipantID] }
        var thoughtHeadline: [Headline]
        var chiefResponders: [Responders]
    }

    static func fixtures() throws -> Fixtures {
        var directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let relative = "schemas/home-chat/fixtures.json"
        while !FileManager.default.fileExists(atPath: directory.appendingPathComponent(relative).path) {
            let parent = directory.deletingLastPathComponent()
            try #require(parent.path != directory.path, "no \(relative) above the test")
            directory = parent
        }
        return try JSONDecoder().decode(Fixtures.self, from: Data(contentsOf: directory.appendingPathComponent(relative)))
    }

    @Test func thoughtHeadlines() throws {
        let cases = try Self.fixtures().thoughtHeadline
        #expect(cases.count > 20)
        for item in cases {
            #expect(rules.thoughtHeadline(item.text) == item.headline, "\(item.name)")
        }
    }

    @Test func chiefResponders() throws {
        let cases = try Self.fixtures().chiefResponders
        #expect(cases.count > 10)
        for item in cases {
            let request = item.request
            let got = rules.chiefResponders(
                request.policy, among: request.participants, author: request.author,
                mentioned: Set(request.mentioned ?? []), repliedTo: request.repliedTo)
            #expect(got == item.responders, "\(item.name)")
        }
    }
}
