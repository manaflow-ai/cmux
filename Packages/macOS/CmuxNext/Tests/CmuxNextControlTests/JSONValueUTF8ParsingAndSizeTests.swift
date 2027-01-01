import CmuxNextSettings
import Foundation
import Testing

struct JSONValueUTF8ParsingAndSizeTests {
    @Test func directUTF8ParserMatchesJSONSerializationAcrossShapesAndEscapes() throws {
        let samples: [String] = [
            "null",
            "true",
            "false",
            "0",
            "-0",
            "42",
            "-9007199254740991",
            "1735000000000",
            "3.141592653589793",
            "-1.5e-10",
            "1E+20",
            "\"\"",
            "\"plain ascii\"",
            "\"escaped \\\" \\\\ \\/ \\b \\f \\n \\r \\t \\u0007 \\u0041 \\u00e9 \\u2603 \\uD83D\\uDE80 🚀\"",
            "[]",
            "{}",
            "[null,true,false,0,-1,12.5,\"a\",[1,2],{\"k\":\"v\"}]",
            "{\"z\":1,\"a\":[{\"html\":\"<div class=\\\"msg\\\">hello\\nworld</div>\",\"seq\":12345}],\"unicode\":\"日本語🎉\"}",
            "  \n\t { \"a\" : 1 , \"a\" : 2 } \r\n ",
        ]
        for sample in samples {
            let data = Data(sample.utf8)
            let parsedData = try JSONValue.parse(data)
            let parsedUTF8 = try JSONValue.parse(utf8: sample)
            let foundationObj = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
            let expected = try #require(JSONValue(foundation: foundationObj))
            #expect(parsedData == expected, "Data parse mismatch for: \(sample)")
            #expect(parsedUTF8 == expected, "UTF8 parse mismatch for: \(sample)")
        }
    }

    @Test func dataParserStillAcceptsUnicodeFormatsSupportedByFoundation() throws {
        let text = #"{"title":"café"}"#
        for encoding in [String.Encoding.utf16LittleEndian, .utf16BigEndian, .utf32LittleEndian, .utf32BigEndian] {
            let data = try #require(text.data(using: encoding))
            let parsed = try JSONValue.parse(data)
            #expect(parsed == .object(["title": .string("café")]))
        }
    }

    @Test func directUTF8ParserRejectsMalformedAndUnsafeInputs() {
        let invalid: [String] = [
            "",
            "   \n\t ",
            "tru",
            "falsee",
            "nul",
            "01",
            "-01",
            "+1",
            "1.",
            ".5",
            "1e",
            "1e+",
            "1e400",
            "[1,]",
            "{\"a\":1,}",
            "{a:1}",
            "{\"a\"}",
            "{\"a\":1} trailing",
            "\"unterminated",
            "\"raw\nnewline\"",
            "\"bad\\xescape\"",
            "\"short\\u123\"",
            "\"badhex\\u123g\"",
            "\"loneHigh\\uD83D\"",
            "\"loneLow\\uDE80\"",
            "\"badPair\\uD83D\\u0041\"",
            String(repeating: "[", count: 600) + String(repeating: "]", count: 600),
        ]
        for sample in invalid {
            #expect(throws: (any Error).self, "Expected parse error for: \(sample)") {
                _ = try JSONValue.parse(utf8: sample)
            }
        }
        // UTF-8 BOM prefix is accepted (matching JSONSerialization).
        let bomData = Data([0xEF, 0xBB, 0xBF]) + Data(#"{"ok":true}"#.utf8)
        #expect((try? JSONValue.parse(bomData)) == .object(["ok": .bool(true)]))

        // Invalid UTF-8 bytes inside plain and escaped JSON strings must be rejected.
        for badUTF8 in [
            Data([0x22, 0xFF, 0xFE, 0x22]),
            Data([0x22, 0x5C, 0x6E, 0xFF, 0x22]),
            Data([0x22, 0xFF, 0x5C, 0x6E, 0x22]),
        ] {
            #expect(throws: (any Error).self) {
                _ = try JSONValue.parse(badUTF8)
            }
        }
    }

    @Test func fitsCompactUTF8MatchesExactUTF8ByteLengthAtEveryBoundary() {
        let values: [JSONValue] = [
            .null,
            .bool(true),
            .bool(false),
            .number(0),
            .number(-0.0),
            .number(-42),
            .number(1_735_000_000_000),
            .number(999_999_999_999_999),
            .number(-999_999_999_999_999),
            .number(12.75),
            .number(1e18),
            .string(""),
            .string("plain"),
            .string("quote\"slash\\tab\tline\nctrl\u{0007}emoji🚀"),
            .array([]),
            .object([:]),
            .object([
                "z": .string("<main class=\"chat\">hello\n\u{0001}🚀</main>"),
                "a": .array([.null, .bool(true), .bool(false), .number(-99), .number(3.5)]),
                "nested": .object(["k1": .string("v1"), "k2": .number(42)]),
            ]),
        ]
        for value in values {
            let exact = value.utf8JSONData(sortedKeys: true).count
            #expect(exact == value.compactText.utf8.count)
            #expect(value.fitsCompactUTF8(maxBytes: exact))
            #expect(value.fitsCompactUTF8(maxBytes: exact + 1))
            #expect(!value.fitsCompactUTF8(maxBytes: exact - 1))
            #expect(!value.fitsCompactUTF8(maxBytes: -1))
        }
    }

    @Test func compareUTF8ParserAndCompactBudgetWithFoundationOnChatSnapshot() throws {
        // Realistic ~200 KiB chat snapshot JSON payload matching live idle chat.snapshot.put traffic.
        let htmlChunk = "<article class=\"msg\" data-id=\"turn-42\"><p>Hello \"world\" — line 1\nline 2\t<code>let x = 1</code> 🚀</p></article>"
        let html = String(repeating: htmlChunk, count: 1600)
        var events: [JSONValue] = []
        events.reserveCapacity(120)
        for i in 0..<120 {
            events.append(.object([
                "seq": .number(Double(i + 1)),
                "sessionId": .string("sess_live_idle_bench"),
                "type": .string("assistant_delta"),
                "text": .string("Sample token payload #\(i) with \"quotes\" and \n newlines"),
                "ts": .number(Double(1_735_000_000_000 + i)),
            ]))
        }
        let payload: JSONValue = .object([
            "v": .number(1),
            "sessionId": .string("sess_live_idle_bench"),
            "savedAt": .number(1_735_000_123_456),
            "width": .number(920),
            "html": .string(html),
            "tail": .object(["events": .array(events)]),
        ])
        let wireData = payload.utf8JSONData(sortedKeys: true)
        let exactBytes = wireData.count

        // Verify parity first.
        let parsed = try JSONValue.parse(wireData)
        #expect(parsed == payload)
        #expect(parsed.fitsCompactUTF8(maxBytes: exactBytes))
        #expect(!parsed.fitsCompactUTF8(maxBytes: exactBytes - 1))

        // Measure before (JSONSerialization + JSONValue(foundation:) + compactText.utf8.count)
        // vs after (JSONValue.parse direct UTF-8 + fitsCompactUTF8).
        let iterations = 15
        let clock = ContinuousClock()
        let oldDuration = try clock.measure {
            for _ in 0..<iterations {
                let obj = try JSONSerialization.jsonObject(with: wireData, options: [.fragmentsAllowed])
                guard let v = JSONValue(foundation: obj) else { throw CocoaError(.propertyListReadCorrupt) }
                #expect(v.compactText.utf8.count <= 1024 * 1024)
            }
        }
        let newDuration = try clock.measure {
            for _ in 0..<iterations {
                let v = try JSONValue.parse(wireData)
                #expect(v.fitsCompactUTF8(maxBytes: 1024 * 1024))
            }
        }
        let oldMs = Double(oldDuration.components.seconds) * 1000 + Double(oldDuration.components.attoseconds) / 1e15
        let newMs = Double(newDuration.components.seconds) * 1000 + Double(newDuration.components.attoseconds) / 1e15
        print("BENCH_JSON_SNAPSHOT bytes=\(exactBytes) iters=\(iterations) old_ms=\(String(format: "%.2f", oldMs)) new_ms=\(String(format: "%.2f", newMs)) speedup=\(String(format: "%.2f", oldMs / max(newMs, 0.001)))x")
    }
}
