import Foundation
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// Recovers after any drop (Leo, 2026-11-30: "it doesnt recover well enough"): a link drop
/// invalidates the chat's session (`AgentSessionDirectory.invalidate`) and the tab's transcript
/// is handed a new store that reads the same turns again from the Mac. A reader scrolled up
/// stays on the row they were reading, at the same offset, instead of being thrown to the
/// newest turn. Behind `experiments.chatKeepsPlaceAcrossReconnect` (off until a real-phone run).
@MainActor
@Suite(.serialized) struct ReconnectKeepsReadingPlaceTests {
    static func store(_ turns: Range<Int>, earlier: Bool = false) -> AgentChatStore {
        let store = AgentChatStore(source: SmoothChatTests.Silent())
        store.nextFrame = nil
        if earlier { store.apply(.earlierHistory(true)) }
        store.apply(.batch(turns.flatMap { SmoothChatTests.turn($0) }))
        return store
    }

    /// A transcript laid out on a phone-sized screen, scrolled up to the middle.
    static func scrolledUp(_ store: AgentChatStore) -> (ChatTranscriptList, AgentChatSurface) {
        let surface = AgentChatSurface()
        let list = ChatTranscriptList(store: store, surface: surface)
        list.collectionView.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        list.boundsMayHaveChanged()
        list.collectionView.layoutIfNeeded()
        surface.following = false
        let middle = list.collectionView.contentSize.height / 2
        list.collectionView.contentOffset.y = middle + 37 - list.collectionView.adjustedContentInset.top
        return (list, surface)
    }

    static func withFlag(_ on: Bool, _ body: () throws -> Void) rethrows {
        let was = ChatTranscriptList.keepsPlaceAcrossReconnect
        ChatTranscriptList.keepsPlaceAcrossReconnect = on
        defer { ChatTranscriptList.keepsPlaceAcrossReconnect = was }
        try body()
    }

    @Test func aDropAndReconnectKeepsTheRowAndOffsetBeingRead() throws {
        try Self.withFlag(true) {
            let (list, surface) = Self.scrolledUp(Self.store(0..<40))
            let before = try #require(list.readingPlace())
            // The link drops; the reconnect hands the tab a new store with the same turns.
            let kept = list.show(store: Self.store(0..<40))
            list.collectionView.layoutIfNeeded()
            #expect(kept)
            #expect(!surface.following)
            #expect(list.carriedPlace == nil)
            let after = try #require(list.readingPlace())
            #expect(after.row == before.row)
            #expect(abs(after.offset - before.offset) < 1)
        }
    }

    @Test func theRowArrivingAfterTheReconnectIsStillRestored() throws {
        try Self.withFlag(true) {
            let (list, _) = Self.scrolledUp(Self.store(0..<40))
            let before = try #require(list.readingPlace())
            // The new store is empty until the Mac's resync lands.
            let fresh = AgentChatStore(source: SmoothChatTests.Silent())
            fresh.nextFrame = nil
            list.show(store: fresh)
            #expect(list.carriedPlace == before)
            fresh.apply(.batch((0..<40).flatMap { SmoothChatTests.turn($0) }))
            list.reload()
            list.collectionView.layoutIfNeeded()
            let after = try #require(list.readingPlace())
            #expect(after.row == before.row)
            #expect(abs(after.offset - before.offset) < 1)
        }
    }

    @Test func aRowTheNewStoreNeverReadsGoesBackToTheNewestTurn() throws {
        try Self.withFlag(true) {
            let (list, _) = Self.scrolledUp(Self.store(0..<40))
            var lost = 0
            list.carriedPlaceLost = { lost += 1 }
            // Only the last turns, nothing older to read: the reader's row is gone.
            list.show(store: Self.store(38..<40))
            list.collectionView.layoutIfNeeded()
            #expect(lost == 1)
            #expect(list.carriedPlace == nil)
        }
    }

    @Test func aMissingRowReadsOlderPagesBeforeGivingUp() throws {
        try Self.withFlag(true) {
            let (list, _) = Self.scrolledUp(Self.store(0..<40))
            let fresh = Self.store(35..<40, earlier: true)
            let source = try #require(fresh.source as? SmoothChatTests.Silent)
            list.show(store: fresh)
            #expect(source.earlierHistoryRequests >= 1)
            #expect(list.carriedPlace != nil)
        }
    }

    @Test func aReaderOnTheNewestTurnStaysOnIt() {
        Self.withFlag(true) {
            let surface = AgentChatSurface()
            let list = ChatTranscriptList(store: Self.store(0..<40), surface: surface)
            list.collectionView.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
            list.boundsMayHaveChanged()
            list.collectionView.layoutIfNeeded()
            #expect(!list.show(store: Self.store(0..<40)))
            #expect(list.carriedPlace == nil)
        }
    }

    @Test func flagOffKeepsTodaysJumpToTheNewestTurn() throws {
        try Self.withFlag(false) {
            let (list, _) = Self.scrolledUp(Self.store(0..<40))
            #expect(list.readingPlace() != nil)
            #expect(!list.show(store: Self.store(0..<40)))
            #expect(list.carriedPlace == nil)
        }
    }
}
