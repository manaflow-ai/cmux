import CmuxNextCompat
import CryptoKit
import Foundation
import Testing
@testable import CmuxNextDaemon

@Suite struct LineTransportRouteScannerAndHexTests {
    @Test func routesPlainEventsAndStreamLinesWithoutJSONDecoder() {
        #expect(LineTransportRouteScanner.scan(Data(#"{"event":"tab-updated","tab":"t1","nested":{"a":[1,2,true,false,null,"x\"y"]}}"#.utf8)) == .event("tab-updated"))
        #expect(LineTransportRouteScanner.scan(Data(#"{"event":"output","surface":42,"generation":7,"data":"aGVsbG8="}"#.utf8)) == .event("output"))
        #expect(LineTransportRouteScanner.scan(Data(#"{"event":"daemon-shutdown","reason_text":"bye"}"#.utf8)) == .event("daemon-shutdown"))
        #expect(LineTransportRouteScanner.scan(Data(#"{"type":"stream_item","stream_id":"s-1","seq":9,"payload":{"k":"v"}}"#.utf8)) == .stream(streamID: "s-1"))
        #expect(LineTransportRouteScanner.scan(Data(#"{"type":"stream_end","stream_id":"s-2"}"#.utf8)) == .stream(streamID: "s-2"))
        #expect(LineTransportRouteScanner.scan(Data(#"{"type":"stream_item","seq":1}"#.utf8)) == .stream(streamID: nil))
    }

    @Test func fallsBackToJSONDecoderForRepliesRefusalsEscapesDuplicatesAndMalformedJSON() {
        // RPC responses and errors must fall back to Envelope decoder.
        #expect(LineTransportRouteScanner.scan(Data(#"{"id":1,"ok":true,"data":{"lines_written_before_read":5}}"#.utf8)) == nil)
        #expect(LineTransportRouteScanner.scan(Data(#"{"id":"1","ok":false,"error":"bad"}"#.utf8)) == nil)
        #expect(LineTransportRouteScanner.scan(Data(#"{"type":"refused","code":"server.busy"}"#.utf8)) == nil)
        // Duplicate routing keys, escaped routing values, non-stream types, and malformed JSON fall back cleanly.
        #expect(LineTransportRouteScanner.scan(Data(#"{"event":"a","event":"b"}"#.utf8)) == nil)
        #expect(LineTransportRouteScanner.scan(Data(#"{"event":"tab\nupdated"}"#.utf8)) == nil)
        #expect(LineTransportRouteScanner.scan(Data(#"{"event":"x","type":"custom"}"#.utf8)) == nil)
        #expect(LineTransportRouteScanner.scan(Data(#"{"event":"x","data":{"broken""#.utf8)) == nil)
        #expect(LineTransportRouteScanner.scan(Data(#"{"event":"x","n":01}"#.utf8)) == nil)
        #expect(LineTransportRouteScanner.scan(Data(#"{"event":"x"} trailing"#.utf8)) == nil)
        #expect(LineTransportRouteScanner.scan(Data(#"{}"#.utf8)) == nil)
        // Invalid JSON escapes and `\u` escapes fall back cleanly to JSONDecoder.
        #expect(LineTransportRouteScanner.scan(Data(#"{"event":"x","a":"\q"}"#.utf8)) == nil)
        #expect(LineTransportRouteScanner.scan(Data(#"{"event":"x","a":"\u12"}"#.utf8)) == nil)
        #expect(LineTransportRouteScanner.scan(Data(#"{"event":"x","a":"\uZZZZ"}"#.utf8)) == nil)
        #expect(LineTransportRouteScanner.scan(Data(#"{"event":"x","a":"\uD800"}"#.utf8)) == nil)
        // Valid non-ASCII UTF-8 (CJK + emoji) stays on the fast path; invalid UTF-8 falls back.
        #expect(LineTransportRouteScanner.scan(Data(#"{"event":"tab-updated","title":"日本語 🚀"}"#.utf8)) == .event("tab-updated"))
        let invalidUTF8: [[UInt8]] = [
            Array(#"{"event":"x","a":""#.utf8) + [0xFF] + Array(#""}"#.utf8),
            Array(#"{"event":"x","a":""#.utf8) + [0xC0, 0xAF] + Array(#""}"#.utf8),
            Array(#"{"event":"x","a":""#.utf8) + [0xED, 0xA0, 0x80] + Array(#""}"#.utf8),
            Array(#"{"event":"x","a":""#.utf8) + [0xE2, 0x82] + Array(#""}"#.utf8),
        ]
        for bytes in invalidUTF8 {
            #expect(LineTransportRouteScanner.scan(Data(bytes)) == nil)
        }
    }

    @Test func hexEncodingMatchesFoundationLowercaseFormatAcrossEdgeCases() {
        let samples: [[UInt8]] = [
            [],
            [0x00],
            [0x09, 0x0a, 0x0f, 0x10, 0x9f, 0xa0, 0xff],
            Array(SHA256.hash(data: Data("cmux-runtime-perf-pr6".utf8))),
        ]
        for sample in samples {
            let expected = sample.map { String(format: "%02x", $0) }.joined()
            #expect(HexEncoding.lowercase(sample) == expected)
        }
    }

    @Test func fastScanMatchesEnvelopeDecoderForRoutedEventsAndStreams() throws {
        let decoder = JSONDecoder()
        let lines = [
            #"{"event":"tab-updated","tab":"t1","nested":{"k":[1,-2.5e2,true,false,null]}}"#,
            #"{"event":"output","surface":1,"generation":2,"data":"YWJj"}"#,
            #"{"event":"daemon-shutdown"}"#,
            #"{"type":"stream_item","stream_id":"st_1","seq":10,"body":{"msg":"hi"}}"#,
            #"{"type":"stream_end","stream_id":"st_2"}"#,
            #"{"type":"stream_item","stream_id":null,"seq":11}"#,
        ]
        for raw in lines {
            let data = Data(raw.utf8)
            let env = try decoder.decode(LineTransport.Envelope.self, from: data)
            let routed = try #require(LineTransportRouteScanner.scan(data))
            if env.type == "stream_item" || env.type == "stream_end" {
                #expect(routed == .stream(streamID: env.streamID))
            } else {
                #expect(routed == .event(try #require(env.event)))
            }
        }
    }
}
