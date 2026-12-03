import SwiftUI
import Testing
import UIKit
@testable import CmuxDesignSystem

/// The rules components carry: the gutter, initials, glyphs, code entry, dots.
@Suite struct ComponentTests {
    /// The alpha of each pixel along the middle line of `view`, drawn at one pixel per point.
    @MainActor
    static func middleLine<V: View>(of view: V, width: Int, height: Int) throws -> [UInt8] {
        let renderer = ImageRenderer(content: view.frame(width: CGFloat(width), height: CGFloat(height)))
        renderer.scale = 1
        let image = try #require(renderer.cgImage)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        let row = height / 2
        return (0..<width).map { pixels[(row * width + $0) * 4 + 3] }
    }

    /// A row with no mark starts its text where a row with a mark does: the gutter keeps its
    /// width whatever the mark is. (It collapsed once: a frame on an empty view is no view.)
    @MainActor @Test func gutterKeepsItsWidthWithoutAMark() throws {
        let column = ListColumn(mark: 32, gap: 8)
        let unmarked = GutterRow(column: column, minHeight: 20) {} content: { Color.black.frame(height: 20) }
        let marked = GutterRow(column: column, minHeight: 20) {
            Color.black.frame(width: 8, height: 8)
        } content: {
            Color.black.frame(height: 20)
        }
        let plain = try Self.middleLine(of: unmarked, width: 100, height: 20)
        let withMark = try Self.middleLine(of: marked, width: 100, height: 20)

        // Nothing is drawn in the gutter or the gap of the unmarked row; its content starts at 40.
        #expect(plain[0..<39].allSatisfy { $0 == 0 }, "the unmarked row drew in its gutter: \(plain.firstIndex { $0 > 0 } ?? -1)")
        #expect(plain[41] == 255)
        #expect(plain[99] == 255, "content fills to the trailing edge")
        // The mark is centered in the gutter, and the content starts at the same x.
        #expect(withMark[16] == 255)
        #expect(withMark[4] == 0 && withMark[28] == 0 && withMark[36] == 0)
        #expect(withMark[41] == 255)
        #expect(plain.firstIndex { $0 > 0 } == withMark[33...].firstIndex { $0 > 0 })
    }

    /// A mark that draws nothing in one branch (a row with no status) keeps the gutter too.
    @MainActor @Test func gutterKeepsItsWidthWhenABranchDrawsNothing() throws {
        let column = ListColumn(mark: 24, gap: 0)
        func row(showsMark: Bool) -> some View {
            GutterRow(column: column, minHeight: 20) {
                if showsMark { Color.black.frame(width: 6, height: 6) }
            } content: {
                Color.black.frame(height: 20)
            }
        }
        let without = try Self.middleLine(of: row(showsMark: false), width: 80, height: 20)
        #expect(without[0..<23].allSatisfy { $0 == 0 })
        #expect(without[25] == 255)
    }

    @Test func initialsAreTheFirstLettersOfTwoWords() {
        #expect(Avatar.initials(of: "Aziz Albahar") == "AA")
        #expect(Avatar.initials(of: "lawrence") == "L")
        #expect(Avatar.initials(of: "ada b. lovelace") == "AB")
        #expect(Avatar.initials(of: "") == "?")
        #expect(Avatar.initials(of: "   ") == "?")
    }

    @Test func teamGlyphsDrawAsEmojiOrAsLetters() {
        #expect(TeamAvatar.isEmoji("🚀"))
        #expect(TeamAvatar.isEmoji("❤️"))
        #expect(TeamAvatar.isEmoji("🇰🇼"))
        #expect(TeamAvatar.isEmoji("👩‍💻"))
        #expect(!TeamAvatar.isEmoji("7"))
        #expect(!TeamAvatar.isEmoji("A"))
        #expect(!TeamAvatar.isEmoji("#"))
        #expect(!TeamAvatar.isEmoji(""))
    }

    @Test func statusDotsTakeTheirTokens() {
        #expect(StatusDot.Kind.online.token == Palette.success)
        #expect(StatusDot.Kind.offline.token == Palette.offline)
        #expect(StatusDot.Kind.failed.token == Palette.danger)
        #expect(StatusDot.Kind.unread.token == Palette.label)
        // The workspace list's waiting disc is yellow; the Chiefs list's needs-you dot is orange.
        #expect(StatusDot.Kind.waiting.token == Palette.warning)
        #expect(StatusDot.Kind.needsYou.token == Palette.needsYou)
        #expect(StatusDot.Kind.waiting.name == StatusDot.Kind.needsYou.name)
        #expect(StatusDot.Kind.allCases.count == 7)
    }

    @Test func presenceShowsFiveDotsThenACount() {
        let many = MacPresenceDots(online: [true, true, true, false, false, true, false, false])
        #expect(many.dots == [true, true, true, false, false])
        #expect(many.overflow == 3)
        let few = MacPresenceDots(online: [true, false])
        #expect(few.dots == [true, false])
        #expect(few.overflow == 0)
        #expect(MacPresenceDots(online: []).dots.isEmpty)
    }

    @Test func teamRowTextStartsAfterTheAvatar() {
        #expect(TeamRow.textLeading == 20 + 36 + 12)
    }

    @Test func codeEntryKeepsOnlyWhatACodeHolds() {
        #expect(CodeEntryCharacters.digits.normalized("12a3-4", length: 6) == "1234")
        #expect(CodeEntryCharacters.alphanumeric.normalized("ab12cd", length: 6) == "AB12CD")
        #expect(CodeEntryCharacters.digits.normalized("12345678", length: 6) == "123456")
        // A pasted sentence gives the word that is a code, not its own first letters.
        #expect(CodeEntryCharacters.alphanumeric.normalized("Your code is 4F7K2Q", length: 6) == "4F7K2Q")
        #expect(CodeEntryCharacters.digits.keyboard == .numberPad)
        #expect(CodeEntryCharacters.alphanumeric.keyboard == .asciiCapable)
    }

    @Test func skeletonShowsAtMostSixRows() {
        #expect(SkeletonList(rows: 40).rows == 6)
        #expect(SkeletonList(rows: 0).rows == 1)
        #expect(SkeletonList().delay == Motion.skeletonDelay)
    }

    @Test func failureOffersATonalRetryOnlyWhenRetryingCanHelp() {
        let failed = EmptyStateView.failure(title: "Couldn't load workspaces", retry: {})
        #expect(failed.primary?.title == "Retry")
        #expect(failed.primary?.kind == .tonal)
        #expect(failed.symbol == "cloud")
        #expect(EmptyStateView.failure(title: "Couldn't load workspaces", retry: nil).primary == nil)
    }

    @Test func catalogSectionsAreTheDocumentedIds() {
        #expect(DesignCatalog.Section.allCases.map(\.id) == ["colors", "type", "metrics", "buttons", "marks", "rows", "states", "motion"])
        #expect(Set(DesignCatalog.Section.allCases.map(\.title)).count == 8)
    }
}
