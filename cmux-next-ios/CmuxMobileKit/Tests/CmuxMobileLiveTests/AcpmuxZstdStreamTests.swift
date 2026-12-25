#if canImport(CmuxMobileLinkFFI)
import CmuxMobileAgentChat
import CmuxMobileLinkFFI
import Foundation
import Testing
@testable import CmuxMobileLive

/// The acpmux channel's zstd stream (`zstd-stream-v2`, PROTOCOL.md "acpmux compression"), read as
/// the phone reads it: envelopes made by the Mac host's own encoder (`ZstdStreamEncoder`, the
/// cmux-mobile-link `StreamEncoder` that hostd runs per channel), cut as the link cuts them,
/// through the phone's Rust reader (the one a channel's `recv` uses) into the connection's joiner.
@Suite struct AcpmuxZstdStreamTests {
    /// A page of a chat's events as `_acpmux/sessions` answers one: tool output that repeats the
    /// same files, as a long chat does.
    static func page(id: Int, events: Range<Int>) -> Data {
        let rows = events.map { i in
            let file = ["src/link.rs", "src/services.rs", "Sources/App/ChatView.swift"][i % 3]
            let lines = (0..<20).map { line in #"\#(line)\tlet step_\#((line * 31 + i / 3) % 89) = read(\\\"\#(file)\\\");\n"# }.joined()
            return #"{"seq":\#(i),"kind":"tool_call_update","msg":{"status":"completed","title":"Read \#(file)","content":[{"type":"text","text":"\#(lines)"}]}}"#
        }
        return Data(#"{"jsonrpc":"2.0","id":\#(id),"result":{"events":[\#(rows.joined(separator: ","))]}}"#.utf8)
    }

    static let messages: [Data] = [
        page(id: 1, events: 0..<400),
        Data(#"{"jsonrpc":"2.0","method":"_acpmux/session_changed","params":{"sessionId":"s-1"}}"#.utf8),
        page(id: 2, events: 400..<500),
        page(id: 3, events: 0..<400),
    ]

    @Test("The channel asks a new Mac for the stream and an older one for deflate")
    func asksForTheStreamAndKeepsDeflate() {
        #expect(AcpmuxConnection.channelArgs["compression"] == "deflate")
        let names = AcpmuxConnection.channelArgs["compressions"]?.split(separator: ",").map(String.init)
        #expect(names == ["zstd-stream-v2", "deflate"])
    }

    @Test("A Mac's stream reads back to its messages, whole, however the link cut it")
    func macFramesReadBackWhateverTheCut() throws {
        for cut in [1, 2, 9, 10, 4093, 16 * 1024, Int.max] {
            let encoder = ZstdStreamEncoder()
            let reader = ZstdStreamReader()
            var joiner = AcpmuxConnection.MessageJoiner()
            var wire: [Int] = []
            for (index, message) in Self.messages.enumerated() {
                let envelope = try encoder.envelope(text: message)
                #expect(envelope.first == 0x01, "every message is an envelope")
                wire.append(envelope.count)
                var read: [Data] = []
                var start = 0
                while start < envelope.count {
                    let end = start + min(cut, envelope.count - start)
                    read += try reader.feed(frame: envelope.subdata(in: start..<end))
                    start = end
                }
                #expect(read == [message], "cut \(cut): message \(index) whole once its last frame came")
                guard let text = read.first else { continue }
                let value = joiner.push(text)
                #expect(value != nil, "cut \(cut): message \(index) parses")
            }
            // The first page again (a chat opened a second time) costs a sliver of the first.
            #expect(wire[3] * 50 < wire[0], "\(wire)")
            #expect(wire[0] * 5 < Self.messages[0].count, "\(wire[0]) of \(Self.messages[0].count)")
        }
    }

    @Test("The stream decodes only in order: a message read without the ones before it is refused")
    func outOfOrderIsRefused() throws {
        let encoder = ZstdStreamEncoder()
        let envelopes = try Self.messages.map { try encoder.envelope(text: $0) }
        let reader = ZstdStreamReader()
        // The page again refers to the first page, which this reader never saw.
        #expect(throws: (any Error).self) { try reader.feed(frame: envelopes[3]) }
        // And the stream stays lost: the first page no longer reads either.
        #expect(throws: (any Error).self) { try reader.feed(frame: envelopes[0]) }
    }

    @Test("A Mac that did not choose the stream is read as before: each frame as it came")
    func olderMacFramesPassThrough() throws {
        let reader = ZstdStreamReader()
        let text = Data(#"{"jsonrpc":"2.0","id":7,"result":{}}"#.utf8)
        let envelope = Data([0x00, 0, 0, 0, 2, 0, 0, 0, 1, 0xAB])
        #expect(try reader.feed(frame: text) == [text])
        #expect(try reader.feed(frame: envelope) == [envelope])
        // The joiner reads the older Mac's text as before.
        var joiner = AcpmuxConnection.MessageJoiner()
        #expect(joiner.push(text)?["id"]?.numberValue == 7)
    }
}
#endif
