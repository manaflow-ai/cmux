// The chat cards' pictures on disk. The rasterizer is iOS-only: these run in the iOS simulator test pass.
#if os(iOS)
import CmuxMobileModel
import Foundation
import ImageIO
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat
@testable import CmuxMobileWorkspaces

/// A chat's grid card was a picture only in memory (`AgentCardRasterizer`, 20 of them), so after
/// a launch, and for the chats past those, a card was empty until it was drawn. Each picture is
/// kept on disk too (`AgentCardPictureStore`), and a card shows it when it was drawn in the same
/// looks, however old its turns are.
@Suite(.serialized) struct AgentCardPictureStoreTests {
    static func store(count: Int = 80, bytes: Int = 24 << 20) -> AgentCardPictureStore {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("card-pictures-\(UUID().uuidString)", isDirectory: true)
        return AgentCardPictureStore(directory: directory, countLimit: count, byteLimit: bytes)
    }

    static func id(_ tab: String, mac: String = "mac", account: String = "acct") -> AgentCardPictureID {
        AgentCardPictureID(accountID: account, macID: mac, tabID: tab)!
    }

    static func save(_ store: AgentCardPictureStore, _ id: AgentCardPictureID, _ text: String, looks: String = "dark") {
        #expect(store.save(Data(text.utf8), for: id, looks: looks, ticket: store.ticket()))
    }

    /// Tab ids repeat across Macs and accounts: each chat keeps its own picture, and a chat no
    /// account owns keeps none.
    @Test func aPictureIsKeptPerAccountMacAndTab() {
        let store = Self.store()
        Self.save(store, Self.id("s1"), "one")
        Self.save(store, Self.id("s1", mac: "other"), "two")
        Self.save(store, Self.id("s1", account: "someone"), "three")
        #expect(store.load(Self.id("s1"), looks: "dark") == Data("one".utf8))
        #expect(store.load(Self.id("s1", mac: "other"), looks: "dark") == Data("two".utf8))
        #expect(store.load(Self.id("s1", account: "someone"), looks: "dark") == Data("three".utf8))
        #expect(store.load(Self.id("s2"), looks: "dark") == nil)
        #expect(AgentCardPictureID(accountID: "", macID: "mac", tabID: "s1") == nil)
        #expect(store.usage().count == 3)
        // Ids that would run together as plain text stay apart.
        Self.save(store, Self.id("b.c", mac: "a"), "left")
        Self.save(store, Self.id("c", mac: "a.b"), "right")
        #expect(store.load(Self.id("b.c", mac: "a"), looks: "dark") == Data("left".utf8))
        #expect(store.load(Self.id("c", mac: "a.b"), looks: "dark") == Data("right".utf8))
    }

    /// A picture drawn in other looks is never handed back (a light picture in dark, one laid
    /// out for another size), and it is deleted. One drawn in the same looks is, whatever it shows.
    @Test func aPictureOfOtherLooksIsRefusedAndDeleted() {
        let store = Self.store()
        let id = Self.id("s1")
        Self.save(store, id, "an old transcript", looks: "dark|402|874")
        #expect(store.looks(of: id) == "dark|402|874")
        #expect(store.load(id, looks: "dark|402|874") == Data("an old transcript".utf8), "stale, same looks: shown")
        #expect(store.load(id, looks: "light|402|874") == nil)
        #expect(store.looks(of: id) == nil, "the picture of other looks is gone")
        #expect(store.load(id, looks: "dark|402|874") == nil)
        #expect(store.usage().count == 0)
    }

    /// One file per chat: a picture in new looks replaces the old one.
    @Test func aNewPictureReplacesTheChatsOldOne() {
        let store = Self.store()
        let id = Self.id("s1")
        Self.save(store, id, "dark picture", looks: "dark")
        Self.save(store, id, "light picture", looks: "light")
        #expect(store.usage().count == 1)
        #expect(store.load(id, looks: "light") == Data("light picture".utf8))
    }

    /// The pictures used longest ago go when there are too many, or too many bytes.
    @Test func thePicturesUsedLongestAgoGoPastTheBounds() throws {
        let store = Self.store(count: 3)
        for name in ["a", "b", "c"] {
            Self.save(store, Self.id(name), name)
            try Self.age(store, by: 0.05)
        }
        // "a" is used again: "b" is now the one used longest ago.
        #expect(store.load(Self.id("a"), looks: "dark") != nil)
        try Self.age(store, by: 0.05)
        Self.save(store, Self.id("d"), "d")
        #expect(store.usage().count == 3)
        #expect(store.load(Self.id("b"), looks: "dark") == nil)
        for name in ["a", "c", "d"] { #expect(store.load(Self.id(name), looks: "dark") != nil, "\(name) stays") }

        let small = Self.store(bytes: 250)
        for name in ["a", "b", "c"] {
            #expect(small.save(Data(repeating: 1, count: 100), for: Self.id(name), looks: "dark", ticket: small.ticket()))
            try Self.age(small, by: 0.05)
        }
        #expect(small.usage().bytes <= 250)
        #expect(small.usage().count == 2)
        #expect(small.load(Self.id("a"), looks: "dark") == nil, "the oldest went")
        // A picture larger than the bound alone is still kept: the one just written stays.
        #expect(small.save(Data(repeating: 1, count: 400), for: Self.id("big"), looks: "dark", ticket: small.ticket()))
        #expect(small.usage().count == 1)
    }

    /// Makes every file kept so far `seconds` older, so "used longest ago" does not hang on the
    /// file system's clock between two writes.
    static func age(_ store: AgentCardPictureStore, by seconds: TimeInterval) throws {
        store.settle()
        for name in (try? FileManager.default.contentsOfDirectory(atPath: store.directory.path)) ?? [] {
            let path = store.directory.appendingPathComponent(name).path
            let date = try #require(try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date)
            try FileManager.default.setAttributes([.modificationDate: date.addingTimeInterval(-seconds)], ofItemAtPath: path)
        }
    }

    /// A closed tab's picture goes, and one drawn before the close is never written after it.
    @Test func aClosedTabsPictureGoesAndIsNotWrittenAgain() {
        let store = Self.store()
        let id = Self.id("s1")
        Self.save(store, id, "kept")
        Self.save(store, Self.id("s2"), "other")
        let drawnBeforeTheClose = store.ticket()
        store.remove(id)
        store.settle()
        #expect(store.load(id, looks: "dark") == nil)
        #expect(!store.save(Data("late".utf8), for: id, looks: "dark", ticket: drawnBeforeTheClose))
        #expect(store.load(id, looks: "dark") == nil)
        #expect(store.load(Self.id("s2"), looks: "dark") != nil, "another chat's stays")
        // An older picture never replaces a newer one.
        let older = store.ticket(), newer = store.ticket()
        #expect(store.save(Data("newer".utf8), for: Self.id("s2"), looks: "dark", ticket: newer))
        #expect(!store.save(Data("older".utf8), for: Self.id("s2"), looks: "dark", ticket: older))
        #expect(store.load(Self.id("s2"), looks: "dark") == Data("newer".utf8))
        // Sign-out: every picture goes, and none drawn before it is written.
        let beforeSignOut = store.ticket()
        store.removeAll()
        store.settle()
        #expect(store.usage().count == 0)
        #expect(!store.save(Data("late".utf8), for: Self.id("s2"), looks: "dark", ticket: beforeSignOut))
    }

    /// The folder is listed once: a new store over the same folder (the next launch) finds the pictures.
    @Test func theNextLaunchFindsThePictures() {
        let first = Self.store()
        Self.save(first, Self.id("s1"), "kept", looks: "dark|1")
        let next = AgentCardPictureStore(directory: first.directory)
        #expect(next.looks(of: Self.id("s1")) == nil, "not listed yet")
        next.prepare()
        #expect(next.looks(of: Self.id("s1")) == "dark|1")
        #expect(next.load(Self.id("s1"), looks: "dark|1") == Data("kept".utf8))
    }
}

/// The rasterizer with pictures on disk: a card with none in memory shows the kept one when its
/// looks are the ones asked for, and the chat as it is now is drawn over it.
@MainActor @Suite(.serialized) struct AgentCardKeptPicturesTests {
    static func card(_ index: Int, scheme: ColorScheme = .dark, reply: String? = nil) -> (AgentCardFeed, AgentCardRasterKey) {
        var turn = AgentTurn(id: "t\(index)", prompt: "Card \(index)", promptAt: Date(timeIntervalSince1970: 0))
        turn.items = [.message(id: "m\(index)", markdown: reply ?? "Reply \(index)")]
        turn.status = .completed
        let feed = AgentCardFeed(store: AgentChatStore(source: AgentCardRasterMemoryTests.Silent()))
        feed.pictureID = AgentCardPictureID(accountID: "acct", macID: "mac", tabID: "s\(index)")
        let key = AgentCardRasterKey.current(feed, turns: [turn], colorScheme: scheme, page: AgentCardRasterMemoryTests.page,
                                             visibleHeight: AgentCardRasterMemoryTests.page.height, topInset: 70, bottomInset: 110,
                                             scale: 3 * 177 / 402, layoutScale: 3)
        return (feed, key)
    }

    static func settle(_ rasterizer: AgentCardRasterizer) async throws {
        let kept = try #require(rasterizer.kept)
        for _ in 0 ..< 2000 where !kept.isSettled { try await Task.sleep(for: .milliseconds(5)) }
        try #require(kept.isSettled, "the pictures are written")
    }

    static func read(_ feed: AgentCardFeed) async throws {
        for _ in 0 ..< 2000 where feed.keptReading { try await Task.sleep(for: .milliseconds(5)) }
        try #require(!feed.keptReading)
    }

    /// The looks a picture's file carries bring back a key of the same layout, marked as kept:
    /// never the key a card asks for, so the chat as it is now is always drawn over it.
    @Test func aKeysLooksRoundTrip() throws {
        var (_, key) = Self.card(0)
        key.textSize = .accessibility2
        key.display = ChatDisplaySettings(zoomStep: 2, fullWidth: false)
        let kept = try #require(AgentCardRasterKey(keptLooks: key.looks))
        #expect(kept.kept && kept.turns.isEmpty)
        #expect(kept.sameLayout(key) && key.mayShow(kept))
        #expect(kept != key)
        #expect(kept.looks == key.looks)
        var light = key
        light.colorScheme = .light
        #expect(!light.mayShow(kept), "never a dark picture in light")
        var wider = key
        wider.page.width += 28
        #expect(!wider.mayShow(kept), "never a picture laid out for another size")
        var larger = key
        larger.textSize = .accessibility3
        #expect(!larger.mayShow(kept), "never a picture in another text size")
        var sharper = key
        sharper.scale = 2
        #expect(!sharper.mayShow(kept), "never a picture of another resolution")
        #expect(AgentCardRasterKey(keptLooks: "dark|402") == nil)
    }

    /// A picture drawn in one launch is the card's picture in the next, before its chat is read:
    /// older turns, the same looks. The chat as it is now is then drawn over it.
    @Test func theNextLaunchShowsThePictureThenDrawsTheChatAsItIs() async throws {
        let store = AgentCardPictureStoreTests.store()
        let first = AgentCardRasterizer(pictures: store)
        let (feed, key) = Self.card(0)
        #expect(first.drawNow(feed, key))
        try await Self.settle(first)
        #expect(store.usage().count == 1)
        print("card-pictures-disk: one picture \(store.usage().bytes) bytes on disk")

        // The next launch: a new rasterizer, the chat with a turn the picture does not have.
        let next = AgentCardRasterizer(pictures: store)
        let (again, newer) = Self.card(0, reply: "A newer reply")
        #expect(again.raster == nil)
        next.want(again, newer)
        #expect(again.keptReading, "the card shows its ground while its picture is read")
        try await Self.read(again)
        let kept = try #require(again.raster)
        #expect(kept.key.kept && newer.mayShow(kept.key), "the kept picture stands in: stale, same looks")
        #expect(!next.isDone(again, newer))
        next.setShown(again, true)
        next.setIdle(true)
        next.frame()
        next.setIdle(false)
        #expect(again.raster?.key == newer, "the chat as it is now is drawn over it")
        #expect(again.outgoing != nil && again.replacements == 1, "the kept picture gives way in a dissolve")
        try await Self.settle(next)
        #expect(store.usage().count == 1, "one picture per chat")
    }

    /// The appearance changed between launches: the dark picture is not shown in light, and it is deleted.
    @Test func aPictureOfAnotherAppearanceIsNeverShown() async throws {
        let store = AgentCardPictureStoreTests.store()
        let first = AgentCardRasterizer(pictures: store)
        let (feed, dark) = Self.card(0)
        #expect(first.drawNow(feed, dark))
        try await Self.settle(first)

        let next = AgentCardRasterizer(pictures: store)
        let (again, light) = Self.card(0, scheme: .light)
        next.want(again, light)
        try await Self.read(again)
        #expect(again.raster == nil, "no dark picture on a light card")
        #expect(store.usage().count == 0, "the picture of other looks is gone")
        // The card is drawn in light, and that is what the launch after shows.
        next.setIdle(true)
        next.frame()
        next.setIdle(false)
        #expect(again.raster?.key == light)
        try await Self.settle(next)
        #expect(store.looks(of: try #require(again.pictureID)) == light.looks)
    }

    /// More chats than memory holds: memory keeps `limit` pictures, the disk all of them, and a
    /// card pushed out of memory takes its picture back from disk as it was drawn, not drawn again.
    @Test func aPicturePushedOutOfMemoryStaysOnDisk() async throws {
        let store = AgentCardPictureStoreTests.store()
        let rasterizer = AgentCardRasterizer(limit: 4, pictures: store)
        let cards = (0 ..< 7).map { Self.card($0) }
        for card in cards { #expect(rasterizer.drawNow(card.0, card.1)) }
        try await Self.settle(rasterizer)
        #expect(cards.filter { $0.0.raster != nil }.count == 4, "memory keeps its limit")
        #expect(store.usage().count == 7, "the disk keeps them all")
        let (feed, key) = cards[0]
        #expect(feed.raster == nil)
        #expect(rasterizer.isDone(feed, key), "on disk as the chat is now: nothing to draw ahead")
        let before = rasterizer.renders
        rasterizer.want(feed, key)
        try await Self.read(feed)
        #expect(feed.raster?.key == key, "read back as the picture it was drawn as")
        rasterizer.setIdle(true)
        rasterizer.frame()
        rasterizer.setIdle(false)
        #expect(rasterizer.renders == before, "not drawn again")
        #expect(cards.filter { $0.0.raster != nil }.count == 4)
    }

    /// More cards on screen than memory holds pictures: the ones past the limit stay live. Taking
    /// the oldest picture from a card on screen made that card ask again, which took the next
    /// card's, for as long as the grid rested (26 chats in one workspace: a page drawn every frame).
    @Test func cardsOnScreenPastMemorysLimitDoNotTakeEachOthersPictures() async throws {
        let rasterizer = AgentCardRasterizer(limit: 3, pictures: AgentCardPictureStoreTests.store())
        let cards = (0 ..< 5).map { Self.card($0) }
        for card in cards {
            rasterizer.setShown(card.0, true)
            rasterizer.want(card.0, card.1)
        }
        for card in cards { try await Self.read(card.0) }
        rasterizer.setIdle(true)
        for _ in 0 ..< 12 { rasterizer.frame() }
        #expect(rasterizer.renders == 3, "three pictures, then nothing more")
        #expect(cards.prefix(3).allSatisfy { $0.0.raster != nil } && cards.suffix(2).allSatisfy { $0.0.raster == nil })
        // A card past the limit asks again (its key changed): still nothing is taken from a card on screen.
        rasterizer.want(cards[4].0, cards[4].1)
        for _ in 0 ..< 4 { rasterizer.frame() }
        #expect(rasterizer.renders == 3)
        // A card leaves the screen: its picture is the one that goes for the card that asks next.
        rasterizer.setShown(cards[1].0, false)
        rasterizer.want(cards[4].0, cards[4].1)
        try await Self.read(cards[4].0)
        for _ in 0 ..< 4 { rasterizer.frame() }
        rasterizer.setIdle(false)
        #expect(rasterizer.renders == 4)
        #expect(cards[4].0.raster != nil && cards[1].0.raster == nil)
        #expect(cards[0].0.raster != nil && cards[2].0.raster != nil, "the cards on screen keep theirs")
    }

    /// A chat that is still being read has no turns yet: its empty page is not drawn over its kept picture.
    @Test func theEmptyPageOfAChatStillLoadingIsNotDrawnOverItsPicture() async throws {
        let store = AgentCardPictureStoreTests.store()
        let first = AgentCardRasterizer(pictures: store)
        let (feed, key) = Self.card(0)
        #expect(first.drawNow(feed, key))
        try await Self.settle(first)

        let next = AgentCardRasterizer(pictures: store)
        let (again, _) = Self.card(0)
        var empty = key
        empty.turns = []
        next.want(again, empty)
        try await Self.read(again)
        #expect(again.raster?.key.kept == true)
        #expect(next.keeps(again, empty) && next.isDone(again, empty))
        next.setIdle(true)
        next.frame()
        next.setIdle(false)
        #expect(again.raster?.key.kept == true, "the kept picture stays")
    }

    /// A closed tab's picture goes, also one still waiting to be written.
    @Test func aClosedTabsPictureIsDeleted() async throws {
        let store = AgentCardPictureStoreTests.store()
        let rasterizer = AgentCardRasterizer(pictures: store)
        let kept = try #require(rasterizer.kept)
        let (feed, key) = Self.card(0)
        let (other, otherKey) = Self.card(1)
        #expect(rasterizer.drawNow(feed, key))
        #expect(rasterizer.drawNow(other, otherKey))
        try await Self.settle(rasterizer)
        #expect(store.usage().count == 2)
        // The grid moves: a picture drawn now waits, and its tab closes before it is written.
        kept.quiet = { false }
        var changed = key
        changed.diffs += 1
        #expect(rasterizer.drawNow(feed, changed))
        #expect(!kept.isSettled, "nothing is written while the grid moves")
        kept.closed(try #require(feed.pictureID))
        kept.quiet = { true }
        kept.drain()
        try await Self.settle(rasterizer)
        store.settle()
        #expect(store.usage().count == 1)
        #expect(store.looks(of: try #require(feed.pictureID)) == nil)
        #expect(store.looks(of: try #require(other.pictureID)) != nil)
    }
}

/// JPEG against HEIC for a chat card's picture, on the simulator: bytes, and the time to write one
/// and to read one back decoded. Records the numbers `AgentCardKeptPictures.encode` was chosen by.
@MainActor @Suite(.serialized) struct AgentCardPictureFormatTests {
    static func heic(_ image: UIImage, quality: CGFloat = 0.7) -> Data? {
        guard let cgImage = image.cgImage else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.heic" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, cgImage, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    @Test func aCardsPictureIsWrittenAndReadBackInAFewMilliseconds() async throws {
        let (source, agent, workspace) = try AgentCardsAheadTests.source()
        let feed = source.cardFeed(agent, workspace)
        try await AgentCardsAheadTests.read(feed)
        let turns = Array(feed.store.turns.suffix(2))
        let hold = AgentChatPreview.PictureHold()
        for _ in 0 ..< 400 where !AgentChatPreview.picturesResident(turns, holding: hold) { try await Task.sleep(for: .milliseconds(10)) }
        let key = AgentCardRasterKey.current(feed, turns: turns, colorScheme: .dark, page: AgentCardsAheadTests.page,
                                             visibleHeight: AgentCardsAheadTests.page.height, topInset: 70, bottomInset: 110,
                                             scale: 3 * 177 / 402, layoutScale: 3)
        let image = try #require(AgentChatPreview.drawing(hold) { AgentCardRasterizer.render(feed, key) })
        let pixels = try #require(image.cgImage)

        func time(_ runs: Int, _ work: () -> Void) -> Double {
            let started = CACurrentMediaTime()
            for _ in 0 ..< runs { work() }
            return (CACurrentMediaTime() - started) * 1000 / Double(runs)
        }
        var heic = Data(), jpeg = Data(), png = Data()
        let heicEncode = time(5) { heic = Self.heic(image) ?? Data() }
        let jpegEncode = time(5) { jpeg = image.jpegData(compressionQuality: 0.7) ?? Data() }
        png = image.pngData() ?? Data()
        try #require(!heic.isEmpty && !jpeg.isEmpty)
        let heicDecode = time(20) { _ = AgentCardKeptPictures.decode(heic, scale: key.scale) }
        let jpegDecode = time(20) { _ = AgentCardKeptPictures.decode(jpeg, scale: key.scale) }
        let line = String(format: "card-pictures-format: %dx%d px, %d bytes in memory; HEIC 0.7: %d bytes, encode %.1f ms, decode %.1f ms; JPEG 0.7: %d bytes, encode %.1f ms, decode %.1f ms; PNG: %d bytes",
                          pixels.width, pixels.height, pixels.bytesPerRow * pixels.height, heic.count, heicEncode, heicDecode,
                          jpeg.count, jpegEncode, jpegDecode, png.count)
        print(line)
        Attachment.record(line, named: "card-pictures-format.txt")
        let kept = try #require(AgentCardKeptPictures.encode(image))
        let decoded = try #require(AgentCardKeptPictures.decode(kept, scale: key.scale)?.cgImage)
        #expect(decoded.width == pixels.width && decoded.height == pixels.height, "the picture comes back at its size")
        #expect(kept.count * 10 < pixels.bytesPerRow * pixels.height, "a tenth of its bytes in memory, or less")
    }
}
#endif
