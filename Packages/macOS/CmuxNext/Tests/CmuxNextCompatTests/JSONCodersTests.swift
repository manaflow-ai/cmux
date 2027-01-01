import CmuxNextCompat
import Foundation
import Testing

/// Verifies that `JSONCoders` cached thread-local encoders and decoders match fresh `JSONEncoder`
/// and `JSONDecoder` byte-for-byte across every formatting/strategy variant, concurrent tasks,
/// short-lived pthreads, and re-entrant custom `Encodable` implementations.
nonisolated struct JSONCodersTests {
    nonisolated private struct Sample: Codable, Equatable, Sendable {
        let zetaKey: String
        let alphaURL: String
        let count: Int
        let date: Date
    }

    nonisolated private struct FloatSample: Encodable, Sendable {
        let pos: Double
        let neg: Double
        let nan: Double
        let ok: Double
    }

    nonisolated private struct ReentrantEnvelope: Encodable, Sendable {
        let rawInner: Data

        func encode(to encoder: any Encoder) throws {
            let decoded = try JSONCoders.decode([String: Int].self, from: rawInner)
            let reencoded = try JSONCoders.encodeSorted(decoded)
            var container = encoder.singleValueContainer()
            try container.encode(String(decoding: reencoded, as: UTF8.self))
        }
    }

    private static let fixedDate = Date(timeIntervalSince1970: 1_766_620_800)
    private static let sample = Sample(
        zetaKey: "hello",
        alphaURL: "https://cmux.com/a/b",
        count: 42,
        date: fixedDate
    )

    @Test func defaultEncodeAndDecodeMatchFreshCoders() throws {
        let expected = try JSONEncoder().encode(Self.sample)
        let actual = try JSONCoders.encode(Self.sample)
        #expect(try JSONDecoder().decode(Sample.self, from: actual) == Self.sample)
        #expect(try JSONCoders.decode(Sample.self, from: expected) == Self.sample)
        #expect(try JSONCoders.withDefaultDecoder { try $0.decode(Sample.self, from: expected) } == Self.sample)
    }

    @Test func formattingAndStrategyVariantsMatchFreshEncoders() throws {
        func fresh(_ configure: (JSONEncoder) -> Void) throws -> Data {
            let e = JSONEncoder()
            configure(e)
            return try e.encode(Self.sample)
        }

        #expect(try JSONCoders.encodeSorted(Self.sample) == fresh { $0.outputFormatting = [.sortedKeys] })
        let noSlash = try JSONCoders.encodeWithoutEscapingSlashes(Self.sample)
        let noSlashText = String(decoding: noSlash, as: UTF8.self)
        #expect(noSlashText.contains("https://cmux.com/a/b"))
        #expect(!noSlashText.contains(#"\/"#))
        #expect(try JSONCoders.decode(Sample.self, from: noSlash) == Self.sample)

        #expect(try JSONCoders.encodeSortedWithoutEscapingSlashes(Self.sample) == fresh {
            $0.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        })
        #expect(try JSONCoders.encodeSnakeSortedWithoutEscapingSlashes(Self.sample) == fresh {
            $0.keyEncodingStrategy = .convertToSnakeCase
            $0.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        })

        let snake = try JSONCoders.encodeSnakeCase(Self.sample)
        let snakeObj = try #require(JSONSerialization.jsonObject(with: snake) as? [String: Any])
        #expect(Set(snakeObj.keys) == ["zeta_key", "alpha_url", "count", "date"])

        let isoUnsorted = try JSONCoders.encodeISO8601(Self.sample)
        #expect(String(decoding: isoUnsorted, as: UTF8.self).contains("2025-12-25T00:00:00Z"))
        #expect(try JSONCoders.decodeISO8601(Sample.self, from: isoUnsorted) == Self.sample)
        let isoSorted = try JSONCoders.encodeISO8601Sorted(Self.sample)
        #expect(isoSorted == (try fresh {
            $0.dateEncodingStrategy = .iso8601
            $0.outputFormatting = [.sortedKeys]
        }))
        #expect(try JSONCoders.decodeISO8601(Sample.self, from: isoSorted) == Self.sample)

        #expect(try JSONCoders.encodePrettySorted(Self.sample) == fresh {
            $0.outputFormatting = [.sortedKeys, .prettyPrinted]
        })
        nonisolated struct SnakeSample: Codable, Equatable, Sendable {
            let zetaKey: String
            let alphaUrl: String
            let count: Int
        }
        let snakeSample = SnakeSample(zetaKey: "hello", alphaUrl: "https://cmux.com/a/b", count: 42)
        let snakeRoundtrip = try JSONCoders.encodeSnakeCase(snakeSample)
        #expect(try JSONCoders.decodeSnakeCase(SnakeSample.self, from: snakeRoundtrip) == snakeSample)

        let secData = try JSONCoders.encodeSecondsSince1970(Self.sample)
        #expect(try JSONCoders.decodeSecondsSince1970(Sample.self, from: secData) == Self.sample)
        let msData = try JSONCoders.encodeMillisecondsSince1970(Self.sample)
        #expect(try JSONCoders.decodeMillisecondsSince1970(Sample.self, from: msData) == Self.sample)
    }

    @Test func nonConformingFloatsMatchDesignCoreEncoding() throws {
        let floats = FloatSample(pos: .infinity, neg: -.infinity, nan: .nan, ok: 1.5)
        let fresh = JSONEncoder()
        fresh.outputFormatting = [.sortedKeys]
        fresh.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan"
        )
        #expect(try JSONCoders.encodeSortedNonConformingFloats(floats) == fresh.encode(floats))
    }

    @Test func reentrantEncodeAndDecodeProduceExpectedOutput() throws {
        let raw = Data(#"{"b":2,"a":1}"#.utf8)
        let encoded = try JSONCoders.encode(ReentrantEnvelope(rawInner: raw))
        let decoded = try JSONCoders.decode(String.self, from: encoded)
        #expect(decoded == #"{"a":1,"b":2}"#)
    }

    @Test func concurrentTasksAndShortLivedThreadsProduceIdenticalResults() async throws {
        let expected = try JSONCoders.encodeSnakeSortedWithoutEscapingSlashes(Self.sample)
        try await withThrowingTaskGroup(of: Data.self) { group in
            for _ in 0..<32 {
                group.addTask {
                    var last = Data()
                    for _ in 0..<50 {
                        last = try JSONCoders.encodeSnakeSortedWithoutEscapingSlashes(Self.sample)
                        let iso = try JSONCoders.encodeISO8601Sorted(Self.sample)
                        let back = try JSONCoders.decodeISO8601(Sample.self, from: iso)
                        #expect(back == Self.sample)
                    }
                    return last
                }
            }
            for try await result in group {
                #expect(result == expected)
            }
        }

        // Exercise pthread TLS destructor on thread exit across short-lived OS threads.
        for _ in 0..<8 {
            let matched = await withCheckedContinuation { continuation in
                Thread.detachNewThread {
                    let data = try? JSONCoders.encodeSnakeSortedWithoutEscapingSlashes(Self.sample)
                    continuation.resume(returning: data == expected)
                }
            }
            #expect(matched)
        }
    }

    @Test func appendJSONStringEscapesControlQuotesAndLineSeparators() throws {
        let samples = [
            "plain-session-123",
            #"quote"backslash\slash/"#,
            "controls:\u{0000}\u{0007}\u{0008}\t\n\u{000C}\r\u{001F}",
            "unicode: café 🚀 line\u{2028}para\u{2029}end",
        ]
        for sample in samples {
            var bytes: [UInt8] = []
            JSONCoders.appendJSONString(sample, to: &bytes, escapeLineSeparators: true)
            let text = String(decoding: bytes, as: UTF8.self)
            #expect(!text.contains("\u{2028}"))
            #expect(!text.contains("\u{2029}"))
            let decoded = try JSONCoders.decode(String.self, from: Data(bytes))
            #expect(decoded == sample)
            #expect(JSONCoders.jsonString(sample, escapeLineSeparators: true) == text)
        }
        let entries = ["msg": #"a"b\c"#, "sep": "x\u{2028}y"]
        let encoded = JSONCoders.jsonObjectString(entries, escapeLineSeparators: true)
        #expect(!encoded.contains("\u{2028}"))
        #expect(try JSONCoders.decode([String: String].self, from: Data(encoded.utf8)) == entries)
        let sorted = JSONCoders.jsonObjectString(["b": "2", "a": "1"], sortedKeys: true)
        #expect(sorted == #"{"a":"1","b":"2"}"#)
    }

    @Test func boxedBooleansStayDistinctFromSignedBytes() {
        let numbers = [NSNumber(value: false), NSNumber(value: Int8(0)), NSNumber(value: true), NSNumber(value: Int8(1))]
        #expect(JSONCoders.jsonString(foundation: numbers, fragmentsAllowed: false) == "[false,0,true,1]")
    }

    @Test func jsonFoundationMatchesJSONSerializationAndRejectsInvalidGraphs() throws {
        let nilString: String? = nil
        let someString: String? = "present"
        let graph: [String: Any] = [
            "boolTrue": true,
            "boolFalse": false,
            "nsBool": NSNumber(value: true),
            "nsBoolFalse": NSNumber(value: false),
            "nsIntOne": NSNumber(value: 1),
            "nsIntZero": NSNumber(value: 0),
            "nsU64": NSNumber(value: UInt64(9_007_199_254_740_993)),
            "nsI64": NSNumber(value: Int64(-9_007_199_254_740_993)),
            "int": -42,
            "u64": UInt64(9_007_199_254_740_993),
            "double": 12.75,
            "nilOpt": nilString as Any,
            "someOpt": someString as Any,
            "null": NSNull(),
            "strings": ["a\"b", "x\u{2028}y"],
            "nested": [["k": "v", "n": 0] as [String: Any]],
        ]
        let fastText = try #require(JSONCoders.jsonString(foundation: graph, sortedKeys: true, escapeLineSeparators: true, fragmentsAllowed: false))
        #expect(!fastText.contains("\u{2028}"))
        #expect(fastText.contains(#""nsBool":true"#))
        #expect(fastText.contains(#""nsBoolFalse":false"#))
        #expect(fastText.contains(#""nsIntOne":1"#))
        #expect(fastText.contains(#""nsIntZero":0"#))
        #expect(fastText.contains(#""nsU64":9007199254740993"#))
        #expect(fastText.contains(#""nsI64":-9007199254740993"#))
        let fastObj = try #require(try JSONSerialization.jsonObject(with: Data(fastText.utf8)) as? NSDictionary)
        let refData = try JSONSerialization.data(withJSONObject: graph, options: [.sortedKeys])
        let refObj = try #require(try JSONSerialization.jsonObject(with: refData) as? NSDictionary)
        #expect(fastObj == refObj)

        #expect(JSONCoders.jsonData(foundation: ["bad": Double.nan], fragmentsAllowed: false) == nil)
        #expect(JSONCoders.jsonData(foundation: ["bad": Double.infinity], fragmentsAllowed: false) == nil)
        #expect(JSONCoders.jsonData(foundation: ["bad": Date()], fragmentsAllowed: false) == nil)
        #expect(JSONCoders.jsonData(foundation: "bare", fragmentsAllowed: false) == nil)
        #expect(JSONCoders.jsonString(foundation: "bare", fragmentsAllowed: true) == #""bare""#)
        #expect(JSONCoders.jsonString(foundation: nilString as Any, fragmentsAllowed: true) == "null")
        #expect(JSONCoders.jsonData(foundation: nilString as Any, fragmentsAllowed: false) == nil)
        #expect(JSONCoders.jsonData(foundation: NSDictionary(object: "v", forKey: NSNumber(value: 1)), fragmentsAllowed: false) == nil)

        var deep: Any = ["leaf": 1]
        for _ in 0..<70 { deep = ["n": deep] }
        #expect(JSONCoders.jsonData(foundation: deep, fragmentsAllowed: false) == nil)

        let raw = Data(#"{"width":390,"chromium_calls":[{"method":"Emulation.setDeviceMetricsOverride","params":{"width":390}}],"mode":"device"}"#.utf8)
        #expect(JSONCoders.rawJSONContainerField("chromium_calls", in: raw) == #"[{"method":"Emulation.setDeviceMetricsOverride","params":{"width":390}}]"#)
        #expect(JSONCoders.rawJSONContainerField("width", in: raw) == nil)
        #expect(JSONCoders.rawJSONContainerField("missing", in: raw) == nil)

        struct Dated: Codable, Equatable { let url: String; let when: Date }
        let sample = Dated(url: "https://example.com/a/b", when: Date(timeIntervalSince1970: 1_735_000_000))
        let pretty = String(decoding: try JSONCoders.encodePrettySortedWithoutEscapingSlashes(sample), as: UTF8.self)
        #expect(pretty.contains("https://example.com/a/b") && pretty.contains("\n"))
        let iso = String(decoding: try JSONCoders.encodeISO8601PrettySorted(sample), as: UTF8.self)
        #expect(iso.contains("2024-12-24T"))
        let sec = try JSONCoders.encodeSecondsSince1970Sorted(sample)
        #expect(try JSONCoders.decodeSecondsSince1970(Dated.self, from: sec) == sample)
        let ms = try JSONCoders.encodeMillisecondsSince1970Sorted(sample)
        #expect(try JSONCoders.decodeMillisecondsSince1970(Dated.self, from: ms) == sample)
    }
}
