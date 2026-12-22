#if os(macOS)
import AppKit
@testable import CmuxMetalTranscript
@testable import CmuxMetalTranscriptCore
import Testing

/// Where a line's text stands in it, as measured in React's page (verify on 26550e7, K-a): its font's ascent and descent are
/// whole pixels and so is the room over them. Split evenly, prose stood 0.67 px lower and about half its lines drew a pixel low.
@MainActor @Suite("Page lines")
struct PageLineTests {
    static func blocks(_ text: String) throws -> [LaidBlock] {
        let document = try CodeCardDrawTests.view(width: 800, text: text).surface.document
        return (0..<document.blockCount).map { document.laidBlock($0).block }
    }

    @Test(arguments: [("Oak ash elm.", 16), ("## Oak ash", 18), ("### Oak ash", 17), ("- Oak ash", 16), ("> Oak ash", 16)] as [(String, CGFloat)])
    func aLinesTextStandsWhereThePagesDoes(text: String, down: CGFloat) throws {
        let line = try #require(try Self.blocks(text).first?.lines.first)
        #expect(line.origin.y - line.top == down)
    }

    @Test func everyLineOfAParagraphStandsAsFarDownItsOwn() throws {
        let lines = try #require(try Self.blocks(String(repeating: "oak ash elm ", count: 60)).first?.lines)
        #expect(lines.count > 3 && lines.allSatisfy { $0.origin.y - $0.top == 16 })
    }

    @Test func inlineCodesFillAndALinksUnderlineStandWhereThePagesDo() throws {
        let block = try #require(try Self.blocks("Oak `ash` [elm](https://example.com/elm).").first), line = try #require(block.lines.first)
        let fill = try #require(block.rects.first { $0.color == MacColor.inlineCodeBackground.index }).rect
        #expect(abs(fill.minY - line.top - 3.25) < 0.001 && abs(fill.maxY - line.top - 19.75) < 0.001, "\(fill) in a line at \(line.top)")
        let under = try #require(block.rects.first { $0.color == MacColor.link.index }).rect
        #expect(under.minY == line.origin.y + 3 && under.height == 1)
    }
}
#endif
