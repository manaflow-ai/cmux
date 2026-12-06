import CmuxHomeCore
import Foundation
import Testing

/// Every client reads a card body as `schemas/chat-card/vectors.json` says (the agent chat pane's chatCard.ts and
/// the `cmux chat card` CLI read the same file): which bodies are cards, which field a refusal names, and the
/// Markdown a client without the kind shows instead.
@Suite struct ChatCardVectorTests {
    struct Case: Decodable {
        var name: String
        var body: String
        var card: String?
        var fallback: String?
        var refusal: String?
    }

    struct Vectors: Decodable { var cases: [Case] }

    static func cases() throws -> [Case] {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../../..").standardizedFileURL
        let data = try Data(contentsOf: repo.appendingPathComponent("schemas/chat-card/vectors.json"))
        return try JSONDecoder().decode(Vectors.self, from: data).cases
    }

    @Test func everyVector() throws {
        let cases = try Self.cases()
        #expect(cases.count >= 20)
        for vector in cases {
            switch ChatCard.parse(vector.body) {
            case .success(let card):
                #expect(card.kind == vector.card, "\(vector.name)")
                #expect(card.markdown == vector.fallback, "\(vector.name)")
            case .failure(let refusal):
                #expect(vector.card == nil, "\(vector.name): refused \(refusal.name)")
                #expect(refusal.name == vector.refusal, "\(vector.name)")
            }
        }
    }

    @Test func aTooLongBodyIsRefused() {
        let note = String(repeating: "a", count: ChatCard.maxBodyBytes)
        #expect(ChatCard.parse(#"{"card":"screen","machine":"m","note":"\#(note)"}"#) == .failure(.tooLong))
    }

    @Test func screenOpensItsAddress() throws {
        guard case .screen(let card) = try ChatCard.parse(#"{"card":"screen","machine":"mini","address":"100.94.9.119"}"#).get() else {
            Issue.record("not a screen card")
            return
        }
        #expect(card.url?.absoluteString == "vnc://100.94.9.119")
    }

    @Test func onlyLocalPagesAreLocal() throws {
        func preview(_ url: String) throws -> ChatCardPreview? {
            if case .preview(let card) = try ChatCard.parse(#"{"card":"preview","url":"\#(url)"}"#).get() { return card }
            return nil
        }
        #expect(try preview("http://127.0.0.1:4200/")?.isLocal == true)
        #expect(try preview("http://localhost:5173/x")?.isLocal == true)
        #expect(try preview("https://example.com/")?.isLocal == false)
        #expect(try preview("https://127.0.0.1.example.com/")?.isLocal == false)
    }
}
