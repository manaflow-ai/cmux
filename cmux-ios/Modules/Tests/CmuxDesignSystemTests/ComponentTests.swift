import SwiftUI
import Testing
import UIKit
@testable import CmuxDesignSystem

/// The rules components carry: the gutter, initials, glyphs, code entry, dots.
@MainActor @Suite struct ComponentTests {
    /// The width `view` takes when nothing stretches it: laid out, never drawn.
    @MainActor
    static func idealWidth(of view: some View) -> CGFloat {
        let host = UIHostingController(rootView: view.fixedSize())
        return host.sizeThatFits(in: CGSize(width: 1000, height: 1000)).width
    }

    /// A row with no mark is as wide as a row with one: the gutter keeps its width whatever the
    /// mark is, so the text starts at the same x. (It collapsed once: a frame on an empty view is
    /// no view, and the text slid left by the gutter.)
    @MainActor @Test func gutterKeepsItsWidthWithoutAMark() {
        let column = ListColumn(mark: 32, gap: 8)
        let unmarked = GutterRow(column: column, minHeight: 20) {} content: {
            Color.black.frame(width: 50, height: 20)
        }
        let marked = GutterRow(column: column, minHeight: 20) {
            Color.black.frame(width: 8, height: 8)
        } content: {
            Color.black.frame(width: 50, height: 20)
        }
        // The gutter, the gap, the content.
        #expect(Self.idealWidth(of: marked) == CGFloat(32 + 8 + 50))
        #expect(Self.idealWidth(of: unmarked) == CGFloat(32 + 8 + 50))
    }

    /// A mark that draws nothing in one branch (a row with no status) keeps the gutter too.
    @MainActor @Test(arguments: [true, false])
    func gutterKeepsItsWidthWhenABranchDrawsNothing(showsMark: Bool) {
        let row = GutterRow(column: ListColumn(mark: 24, gap: 0), minHeight: 20) {
            if showsMark { Color.black.frame(width: 6, height: 6) }
        } content: {
            Color.black.frame(width: 50, height: 20)
        }
        #expect(Self.idealWidth(of: row) == CGFloat(24 + 50))
    }

    /// Why the gutter is a stack around the mark and not a frame on it: a frame on a mark that
    /// draws nothing is no view, and the row loses the gutter's width. This is the layout the
    /// row had when its text slid left; it shows the measurement above can tell the two apart.
    @MainActor @Test func aFrameOnAnEmptyMarkCollapses() {
        struct FrameOnTheMark<Mark: View>: View {
            @ViewBuilder var mark: Mark
            var body: some View {
                HStack(spacing: 0) {
                    mark.frame(width: 32)
                    Color.black.frame(width: 50, height: 20)
                }
            }
        }
        #expect(Self.idealWidth(of: FrameOnTheMark { Color.black.frame(width: 8, height: 8) }) == CGFloat(32 + 50))
        #expect(Self.idealWidth(of: FrameOnTheMark {}) == CGFloat(50))
    }

    /// A mark wider than the gutter (a 28 pt avatar in the 22 pt column) does not push the text.
    @MainActor @Test func aWideMarkDoesNotMoveTheText() {
        let row = GutterRow(column: ListColumn(mark: 22, gap: 14), minHeight: 20) {
            Color.black.frame(width: 28, height: 28)
        } content: {
            Color.black.frame(width: 50, height: 20)
        } trailing: {
            Color.black.frame(width: 10, height: 10)
        }
        #expect(Self.idealWidth(of: row) == CGFloat(22 + 14 + 50 + 10))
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

    @MainActor @Test func presenceShowsFiveDotsThenACount() {
        let many = MacPresenceDots(online: [true, true, true, false, false, true, false, false])
        #expect(many.dots == [true, true, true, false, false])
        #expect(many.overflow == 3)
        let few = MacPresenceDots(online: [true, false])
        #expect(few.dots == [true, false])
        #expect(few.overflow == 0)
        #expect(MacPresenceDots(online: []).dots.isEmpty)
    }

    @Test func teamRowTextStartsAfterTheAvatar() {
        #expect(TeamRow.textLeading == CGFloat(20 + 36 + 12))
    }

    /// A list that does not know a team's Macs says nothing about them: never "No Macs".
    @Test func teamRowWithoutPresenceSaysNothingAboutMacs() {
        #expect(TeamRow.presenceWords(dots: nil, overflow: 0) == "")
        #expect(TeamRow.presenceWords(dots: [], overflow: 0) == "No Macs")
        #expect(TeamRow.presenceWords(dots: [true, false], overflow: 1) == "1 of 3 Macs online")
    }

    /// VoiceOver counts every online Mac, the ones past the five dots too.
    @Test func teamRowCountsOnlineMacsPastTheDots() {
        let five = [true, true, true, true, true]
        #expect(TeamRow.presenceWords(dots: five, overflow: 2, online: 6) == "6 of 7 Macs online")
        #expect(TeamRow.presenceWords(dots: five, overflow: 2) == "5 of 7 Macs online")
    }

    /// A row given the list's kind has the same gutter as one given that kind's column.
    @MainActor @Test func gutterRowFollowsItsListKind() {
        let column = ListColumn.grouped(.large)
        let byKind = GutterRow(.grouped) {
            Color.black.frame(width: 8, height: 8)
        } content: {
            Color.black.frame(width: 50, height: 20)
        }
        .environment(\.dynamicTypeSize, .large)
        #expect(Self.idealWidth(of: byKind) == column.text + 50)
    }

    /// An avatar that grows with the text stops at twice its size.
    @Test func scalingAvatarsStopAtTwiceTheirSize() {
        #expect(Avatar.side(40, textScale: 1) == 40)
        #expect(Avatar.side(40, textScale: 1.5) == 60)
        #expect(Avatar.side(40, textScale: 3) == 80)
    }

    /// Unbroken text shrinks until its longest word fits, to half its size at most.
    @Test func unbrokenTextShrinksToFitItsLongestWord() {
        #expect(UnbrokenText.scale(longestWord: 80, lineWidth: 100) == 1)
        #expect(UnbrokenText.scale(longestWord: 200, lineWidth: 0) == 1, "the width is not known yet")
        #expect(UnbrokenText.scale(longestWord: 110, lineWidth: 100) == CGFloat(99) / CGFloat(110))
        #expect(UnbrokenText.scale(longestWord: 400, lineWidth: 100) == 0.5)
    }

    /// The welcome intro's times stay in order on its one clock.
    @Test func welcomeIntroTimesAreInOrder() {
        #expect(WelcomeMotion.cursorOnAt < WelcomeMotion.cursorCycle)
        #expect(WelcomeMotion.controlsFade < WelcomeMotion.reducedFade)
        #expect(WelcomeMotion.reducedFade < WelcomeMotion.reducedSettle)
        #expect(WelcomeMotion.controlsStartOpacity > 0 && WelcomeMotion.controlsStartOpacity < 1)
        #expect(WelcomeSizing.signInIcon < WelcomeSizing.signInIconMax)
        #expect(WelcomeSizing.signInIconSlot < WelcomeSizing.signInIconSlotMax)
        #expect(Dimming.disabled == 0.4)
        #expect(Dimming.leaving == 0.5)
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

    @MainActor @Test func skeletonShowsAtMostSixRows() {
        #expect(SkeletonList(rows: 40).rows == 6)
        #expect(SkeletonList(rows: 0).rows == 1)
        #expect(SkeletonList().delay == Motion.skeletonDelay)
    }

    @MainActor @Test func failureOffersATonalRetryOnlyWhenRetryingCanHelp() {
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
