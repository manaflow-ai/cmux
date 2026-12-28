import CmuxNextDaemon
import CmuxNextSettings
import Foundation
import Testing

struct JSONValueCompactUTF8ParityTests {
    @Test func pageContractCompactUTF8MatchesRenderAndRoundTrips() throws {
        let value: CmuxNextSettings.JSONValue = .object([
            "z": .string("hello \"world\"\n\\path\t\u{0007}🚀"),
            "a": .array([.null, .bool(true), .bool(false), .number(0), .number(-42), .number(12.75), .number(1e18)]),
            "m": .object(["k": .number(1_735_000_000_000)]),
        ])
        var rendered = ""
        value.appendCompactText(to: &rendered)
        #expect(value.compactText == rendered)
        let parsedSorted = try CmuxNextSettings.JSONValue.parse(value.compactUTF8Data(sortedKeys: true))
        let parsedUnsorted = try CmuxNextSettings.JSONValue.parse(value.compactUTF8Data(sortedKeys: false))
        #expect(parsedSorted == value)
        #expect(parsedUnsorted == value)
    }

    @Test func daemonJSONValueDecodeMatchesJSONEncoderRoundtrip() throws {
        struct Row: Codable, Equatable { let id: Int; let title: String; let score: Double; let active: Bool; let note: String? }
        let wire: CmuxNextDaemon.JSONValue = .array([
            .object(["id": .number(1), "title": .string("a\"b\\c\nline"), "score": .number(3.5), "active": .bool(true), "note": .null]),
            .object(["id": .number(-7), "title": .string("plain"), "score": .number(0), "active": .bool(false), "note": .string("ok")]),
        ])
        let decoded = try wire.decode([Row].self)
        let expected = try JSONDecoder().decode([Row].self, from: JSONEncoder().encode(wire))
        #expect(decoded == expected)
    }
}
