#if canImport(CmuxMobileLinkFFI)
import CmuxMobileAgentChat
import CmuxMobileLinkFFI
import CryptoKit
import Foundation
import Testing
@testable import CmuxMobileLive

/// The acpmux channel's zstd stream (`zstd-stream-v2`, PROTOCOL.md "acpmux compression"), read as
/// the phone reads it: the link's frames a real Mac host sent (`AcpmuxZstdStreamFixture`, written
/// by cmux-mobile-host's `acpmux_zstd_stream.rs`) through the phone's Rust reader, the one a
/// channel's `recv` uses, into the connection's joiner.
@Suite struct AcpmuxZstdStreamTests {
    @Test("The channel asks a new Mac for the stream and an older one for deflate")
    func asksForTheStreamAndKeepsDeflate() {
        #expect(AcpmuxConnection.channelArgs["compression"] == "deflate")
        let names = AcpmuxConnection.channelArgs["compressions"]?.split(separator: ",").map(String.init)
        #expect(names == ["zstd-stream-v2", "deflate"])
    }

    @Test("A Mac's stream reads back to its messages, whole, however the link cut it")
    func macFramesReadBackWhateverTheCut() throws {
        let wire = AcpmuxZstdStreamFixture.wire.map { Data(base64Encoded: $0)! }
        for cut in [1, 2, 9, 10, 4093, 16 * 1024, Int.max] {
            let reader = ZstdStreamReader()
            var joiner = AcpmuxConnection.MessageJoiner()
            for (index, bytes) in wire.enumerated() {
                #expect(bytes.first == 0x01, "every message is an envelope")
                var messages: [Data] = []
                var start = 0
                while start < bytes.count {
                    let end = start + min(cut, bytes.count - start)
                    messages += try reader.feed(frame: bytes.subdata(in: start..<end))
                    start = end
                }
                let want = AcpmuxZstdStreamFixture.texts[index]
                #expect(messages.count == 1, "cut \(cut): message \(index) whole once its last frame came")
                guard let text = messages.first else { continue }
                #expect(text.count == want.bytes)
                #expect(SHA256.hash(data: text).map { String(format: "%02x", $0) }.joined() == want.sha256)
                let value = joiner.push(text)
                #expect(value?["id"]?.numberValue == Double(want.id), "cut \(cut): message \(index)")
            }
        }
    }

    @Test("The stream decodes only in order: a message read without the ones before it is refused")
    func outOfOrderIsRefused() throws {
        let wire = AcpmuxZstdStreamFixture.wire.map { Data(base64Encoded: $0)! }
        let reader = ZstdStreamReader()
        // The page again (message 3) refers to the first page, which this reader never saw.
        #expect(throws: (any Error).self) { try reader.feed(frame: wire[2]) }
        // And the stream stays lost: the first page no longer reads either.
        #expect(throws: (any Error).self) { try reader.feed(frame: wire[0]) }
    }

    @Test("A Mac that did not choose the stream is read as before: each frame as it came")
    func olderMacFramesPassThrough() throws {
        let reader = ZstdStreamReader()
        let text = Data(#"{"jsonrpc":"2.0","id":7,"result":{}}"#.utf8)
        let envelope = Data([0x00, 0, 0, 0, 2, 0, 0, 0, 1, 0xAB])
        #expect(try reader.feed(frame: text) == [text])
        #expect(try reader.feed(frame: envelope) == [envelope])
    }
}
#endif
