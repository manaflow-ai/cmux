import Foundation
import Testing
@testable import CmuxNextDaemon

/// T7 (digest self-repair): the host's idle `digest` line with its policy-free `screen` becomes a view event, in
/// stream order, and never one older than the last READY. Before this the view dropped every `digest` line.
@Suite struct TerminalScreenDigestDecodingTests {
    private let surface = SurfaceID(rawValue: 7)

    private func line(generation: UInt64 = 3, offset: UInt64 = 120, screen: String?) -> Data {
        let screenField = screen.map { #","screen":\#($0)"# } ?? ""
        return Data(#"{"event":"digest","surface":7,"generation":\#(generation),"offset":\#(offset),"version":1,"sha256":"\#(String(repeating: "ab", count: 32))"\#(screenField)}"#.utf8)
    }

    private let screen = #"{"version":1,"alt":true,"cols":80,"rows":3,"cursor":[4,2],"row_hashes":["0000000000000001","ffffffffffffffff","0123456789abcdef"]}"#

    /// Red before T7: the view dropped every `digest` line (`default: return nil`).
    @Test func aDigestLineWithAScreenIsNotDropped() {
        #expect(TerminalAttachment.decodeAttachLine(name: "digest", line: line(screen: screen), surface: surface) != nil)
    }

    @Test func aDigestWithItsScreenIsAViewEvent() throws {
        let decoded = try #require(TerminalAttachment.decodeAttachLine(name: "digest", line: line(screen: screen), surface: surface))
        #expect(decoded.event == .digest(TerminalScreenDigest(
            generation: 3, offset: 120, version: 1, alternate: true, cols: 80, rows: 3, cursorX: 4, cursorY: 2,
            rowHashes: [1, .max, 0x0123_4567_89AB_CDEF])))
        #expect(decoded.generation == 3)
    }

    @Test func aDigestWithoutAUsableScreenIsNot() {
        // An older host: no `screen`.
        #expect(TerminalAttachment.decodeAttachLine(name: "digest", line: line(screen: nil), surface: surface) == nil)
        // Malformed: fewer hashes than rows, a short hash, a cursor that is not a pair.
        for bad in [#"{"version":1,"alt":false,"cols":80,"rows":2,"cursor":[0,0],"row_hashes":["0000000000000001"]}"#,
                    #"{"version":1,"alt":false,"cols":80,"rows":1,"cursor":[0,0],"row_hashes":["01"]}"#,
                    #"{"version":1,"alt":false,"cols":80,"rows":1,"cursor":[0],"row_hashes":["0000000000000001"]}"#,
                    // A sign is not a hex digit, although `UInt64(_:radix:)` takes one.
                    #"{"version":1,"alt":false,"cols":80,"rows":1,"cursor":[0,0],"row_hashes":["+000000000000001"]}"#,
                    // A later host's shape: no digest to compare, and not a line that fails to decode.
                    #"{"version":2,"alt":false,"cols":80,"rows":1,"cursor":{"x":0,"y":0},"row_hashes":["0000000000000001"]}"#] {
            #expect(TerminalAttachment.decodeAttachLine(name: "digest", line: line(screen: bad), surface: surface) == nil)
        }
        // Another surface's digest.
        let other = Data(#"{"event":"digest","surface":8,"generation":3,"offset":1,"screen":\#(screen)}"#.utf8)
        #expect(TerminalAttachment.decodeAttachLine(name: "digest", line: other, surface: surface) == nil)
    }

    @Test func aDigestFromBeforeTheLastReadyIsDropped() throws {
        var sequencer = TerminalSnapshotSequencer()
        func admit(generation: UInt64, offset: UInt64) throws -> TerminalChannelEvent? {
            sequencer.admit(try #require(TerminalAttachment.decodeAttachLine(
                name: "digest", line: line(generation: generation, offset: offset, screen: screen), surface: surface)))
        }
        // No READY yet: it passes.
        #expect(try admit(generation: 1, offset: 10) != nil)
        let ready = TerminalSnapshotFrame(phase: .ready, generation: 3, offset: 100, version: 1, cols: 80, rows: 3, data: Data([1]))
        #expect(sequencer.admit(DecodedAttachLine(event: .snapshot(ready))) != nil)
        // Older generation, or the READY's generation before its cut: that screen was replaced.
        #expect(try admit(generation: 2, offset: 500) == nil)
        #expect(try admit(generation: 3, offset: 99) == nil)
        // At or after the cut: the current screen.
        #expect(try admit(generation: 3, offset: 100) != nil)
        #expect(try admit(generation: 4, offset: 0) != nil)
    }
}
