#if os(iOS)
import CmuxMobileAgentChat
import CmuxMobileDesign
import CmuxMobileModel
import QuartzCore
import SwiftUI
import UIKit

extension AgentCardRasterKey {
    /// What a picture depends on for its looks (`sameLayout`), as text: its file on disk carries
    /// it (`AgentCardPictureStore`), so a picture is read back only for the looks it was drawn in.
    var looks: String {
        func number(_ value: CGFloat) -> String { Double(value).description }
        let size = DynamicTypeSize.allCases.firstIndex(of: textSize) ?? -1
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let display = (try? encoder.encode(display)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        return [colorScheme == .dark ? "dark" : "light", number(page.width), number(page.height), number(visibleHeight),
                number(topInset), number(bottomInset), number(scale), layoutScale.map(number) ?? "-", String(size),
                display].joined(separator: "|")
    }

    /// The key of a picture read from disk, from its file's looks: the same layout as the key it
    /// was drawn for, its turns not known (`kept`). Nil when the text is not a key's looks.
    init?(keptLooks: String) {
        let parts = keptLooks.split(separator: "|", maxSplits: 9, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 10, parts[0] == "dark" || parts[0] == "light" else { return nil }
        let numbers = parts[1 ... 6].map { Double($0) }
        guard numbers.allSatisfy({ $0 != nil }), let size = Int(parts[8]), DynamicTypeSize.allCases.indices.contains(size),
              let display = try? JSONDecoder().decode(ChatDisplaySettings.self, from: Data(parts[9].utf8)) else { return nil }
        let layoutScale: CGFloat?
        if parts[7] == "-" { layoutScale = nil } else if let value = Double(parts[7]) { layoutScale = value } else { return nil }
        let values = numbers.map { CGFloat($0 ?? 0) }
        self.init(turns: [], colorScheme: parts[0] == "dark" ? .dark : .light, page: CGSize(width: values[0], height: values[1]),
                  visibleHeight: values[2], topInset: values[3], bottomInset: values[4], scale: values[5],
                  layoutScale: layoutScale, textSize: DynamicTypeSize.allCases[size], display: display, kept: true)
    }
}

/// The chat cards' pictures on disk (`AgentCardPictureStore`), for `AgentCardRasterizer`.
///
/// A chat's card was a picture only in memory: after a launch, and for the chats past the 20
/// pictures memory holds, a card was empty or laid its transcript out again until it was drawn.
/// Each picture drawn is now also written to disk, and a card with none in memory shows the one
/// on disk when it was drawn in the same looks, however old its turns are, until the chat as it
/// is now is drawn over it.
///
/// - Written off the main thread, one at a time, the newest per chat: a write starts only while
///   the grid rests or a page covers it (`quiet`) and the main run loop is at rest, never in a
///   zoom or while the grid scrolls.
/// - Read and decoded off the main thread, one at a time.
/// - JPEG, as a terminal's last frame is: measured against HEIC on the simulator, see `encode`.
@MainActor
final class AgentCardKeptPictures {
    let store: AgentCardPictureStore
    /// Whether a write may start now: the grid rests, or a page covers it.
    var quiet: @MainActor () -> Bool = { true }

    /// A kept picture gives way to the chat as it is now in a dissolve this long (seconds).
    static let fade = 0.2
    /// A chat made a moment ago may hand its turns over just after (a source that reads them
    /// off the main thread without saying it loads): its empty page is not drawn over its kept
    /// picture before this long (seconds).
    static let grace = 2.0

    private struct Write: @unchecked Sendable {
        var id: AgentCardPictureID
        var looks: String
        var image: UIImage
        var ticket: Int
    }

    /// Pictures waiting for their write, oldest first, one per chat; and the one being written.
    private var writes: [Write] = []
    private var writing: Write?
    private var drains = false
    /// Pictures read before their card was made (`preload`), by chat, nearest the open tab first.
    private(set) var preloaded: [(id: AgentCardPictureID, key: AgentCardRasterKey, image: UIImage)] = []
    private var preloading: Task<Void, Never>?
    /// Chats with no picture on disk, as far as this launch read: not asked for again until one is saved.
    private var missing: Set<AgentCardPictureID> = []
    /// Pictures written and read (tests and the rig's log).
    private(set) var saved = 0
    private(set) var reads = 0

    init(store: AgentCardPictureStore) {
        self.store = store
    }

    /// The chat's file: its account, Mac and tab. Mock chats (DEBUG, mock data on) have no
    /// account and are kept under a name no account has.
    static func id(accountID: String?, macID: String, tabID: String) -> AgentCardPictureID? {
        var account = accountID ?? ""
        #if DEBUG
        if account.isEmpty, DeveloperOptions.mockContentEnabled { account = "mock" }
        #endif
        return AgentCardPictureID(accountID: account, macID: macID, tabID: tabID)
    }

    // MARK: Writing

    /// `image` was drawn for `key`: it goes to disk when the screen is quiet. A picture of the
    /// same chat still waiting is replaced.
    func drew(_ feed: AgentCardFeed, _ key: AgentCardRasterKey, _ image: UIImage) {
        guard let id = feed.pictureID else { return }
        feed.onDisk = key
        missing.remove(id)
        writes.removeAll { $0.id == id }
        writes.append(Write(id: id, looks: key.looks, image: image, ticket: store.ticket()))
        drain()
    }

    /// The screen went quiet (the grid came to rest, a page covers it): waiting pictures are written.
    func drain() {
        guard !drains, !writes.isEmpty, quiet() else { return }
        drains = true
        Task { @MainActor [weak self] in
            while let self, !self.writes.isEmpty {
                await WorkspaceTabsSource.mainRunLoopAtRest()
                let started = CACurrentMediaTime()
                guard self.quiet(), !self.writes.isEmpty else { break }
                let next = self.writes.removeFirst()
                self.writing = next
                let store = self.store
                let before = (CACurrentMediaTime() - started) * 1000
                let result = await Task.detached(priority: .utility) { () -> (bytes: Int, ms: Double)? in
                    let began = CACurrentMediaTime()
                    guard let data = Self.encode(next.image),
                          store.save(data, for: next.id, looks: next.looks, ticket: next.ticket) else { return nil }
                    return (data.count, (CACurrentMediaTime() - began) * 1000)
                }.value
                let landed = CACurrentMediaTime()
                self.writing = nil
                if let result {
                    self.saved += 1
                    let main = before + (CACurrentMediaTime() - landed) * 1000
                    tabsLog.debug("card pictures: wrote \(next.id.tabID, privacy: .public) \(result.bytes) bytes, \(result.ms, format: .fixed(precision: 1)) ms off the main thread, \(main, format: .fixed(precision: 3)) ms on it")
                }
            }
            self?.drains = false
        }
    }

    /// Nothing waits to be written (tests).
    var isSettled: Bool { writes.isEmpty && writing == nil }

    /// JPEG at 0.7. Measured on the iPhone simulator for a chat page at a grid card's resolution
    /// (531 x 1155 pixels, 2.5 MB in memory; `AgentCardPictureFormatTests`): JPEG 95 KB, 1.5 ms
    /// to encode, 2.6 ms to decode; HEIC at 0.7 45 KB, 154 ms to encode, 21 ms to decode. HEIC
    /// halves the file, but a picture is written each time a card is drawn and twenty are read
    /// before the first grid of a launch, so the time counts for more than the 4 MB it would
    /// save over 80 chats.
    nonisolated static func encode(_ image: UIImage) -> Data? {
        image.jpegData(compressionQuality: 0.7)
    }

    /// The picture decoded here, off the main thread, so showing it decodes nothing.
    nonisolated static func decode(_ data: Data, scale: CGFloat) -> UIImage? {
        UIImage(data: data, scale: max(scale, 0.01))?.preparingForDisplay()
    }

    // MARK: Reading

    private struct Read: @unchecked Sendable {
        var looks: String
        var image: UIImage
        var bytes: Int
        var ms: Double
    }

    /// The last read asked for: reads run one after another (a grid that builds eight cards in
    /// one update decodes eight pictures in a row, not at once).
    private var lastRead: Task<Void, Never>?

    /// The chat's picture from disk, read and decoded off the main thread, after the reads asked
    /// for before it; nil when none is kept in `looks` (nil: whatever looks it was drawn in). One
    /// drawn in other looks is deleted.
    private func load(_ id: AgentCardPictureID, looks: String?) async -> (key: AgentCardRasterKey, image: UIImage)? {
        let previous = lastRead
        let read = Task { @MainActor [weak self] () -> (key: AgentCardRasterKey, image: UIImage)? in
            await previous?.value
            return await self?.loadNow(id, looks: looks)
        }
        lastRead = Task { @MainActor in _ = await read.value }
        return await read.value
    }

    private func loadNow(_ id: AgentCardPictureID, looks: String?) async -> (key: AgentCardRasterKey, image: UIImage)? {
        let started = CACurrentMediaTime()
        // The newest picture of the chat may still wait for its write.
        if let waiting = writes.last(where: { $0.id == id }) ?? writing.flatMap({ $0.id == id ? $0 : nil }),
           looks == nil || looks == waiting.looks, let key = AgentCardRasterKey(keptLooks: waiting.looks) {
            return (key, waiting.image)
        }
        guard !missing.contains(id) else { return nil }
        let store = store
        let before = (CACurrentMediaTime() - started) * 1000
        let read = await Task.detached(priority: .userInitiated) { () -> Read? in
            let began = CACurrentMediaTime()
            store.prepare()
            guard let kept = store.looks(of: id), let key = AgentCardRasterKey(keptLooks: kept),
                  let data = store.load(id, looks: looks ?? kept) else { return nil }
            guard let image = Self.decode(data, scale: key.scale) else {
                store.remove(id)
                return nil
            }
            return Read(looks: kept, image: image, bytes: data.count, ms: (CACurrentMediaTime() - began) * 1000)
        }.value
        let landed = CACurrentMediaTime()
        guard let read, let key = AgentCardRasterKey(keptLooks: read.looks) else {
            missing.insert(id)
            return nil
        }
        reads += 1
        let main = before + (CACurrentMediaTime() - landed) * 1000
        tabsLog.debug("card pictures: read \(id.tabID, privacy: .public) \(read.bytes) bytes, \(read.ms, format: .fixed(precision: 1)) ms off the main thread, \(main, format: .fixed(precision: 3)) ms on it")
        return (key, read.image)
    }

    /// A card has no picture in memory: its kept one is read (a built card shows its ground for
    /// those few milliseconds, `AgentCardFeed.keptReading`) and handed to `adopt`. `looks`: the
    /// looks the card asks for, when it has asked; nil: whatever looks the picture was drawn in
    /// (`AgentCardRasterizer.adopt` lets one of other looks go).
    func read(_ feed: AgentCardFeed, looks: String?, adopt: @escaping @MainActor (AgentCardRasterKey, UIImage) -> Void) {
        guard let id = feed.pictureID, !feed.keptReading, feed.raster == nil, !missing.contains(id) else { return }
        feed.keptReading = true
        Task { @MainActor [weak self, weak feed] in
            let read = await self?.load(id, looks: looks)
            guard let feed else { return }
            feed.keptReading = false
            // Drawn meanwhile: the chat as it is now stays.
            guard let read, feed.raster == nil else { return }
            adopt(read.key, read.image)
        }
    }

    /// The pictures of `ids` (nearest the open tab first) are read ahead of their cards, one at
    /// a time, while `room()` says memory has room for one more: a card made later takes its
    /// picture in the same update (`take`). `looks`: the looks cards are drawn in now, when a
    /// card was built in this launch; a picture of other looks is deleted, not read.
    /// `made(id)`: the chat's card was made meanwhile, and reads its picture itself.
    func preload(_ ids: [AgentCardPictureID], looks: String?, made: @escaping @MainActor (AgentCardPictureID) -> Bool,
                 room: @escaping @MainActor () -> Bool) {
        preloading?.cancel()
        preloading = Task { @MainActor [weak self] in
            for id in ids {
                guard let self, !Task.isCancelled, room() else { return }
                if made(id) || self.preloaded.contains(where: { $0.id == id }) || self.missing.contains(id) { continue }
                guard let read = await self.load(id, looks: looks), !Task.isCancelled, room(), !made(id) else { continue }
                if !self.preloaded.contains(where: { $0.id == id }) { self.preloaded.append((id, read.key, read.image)) }
            }
        }
    }

    func stopPreloading() {
        preloading?.cancel()
        preloading = nil
    }

    /// The picture read ahead for `id`, handed over once.
    func take(_ id: AgentCardPictureID) -> (key: AgentCardRasterKey, image: UIImage)? {
        guard let index = preloaded.firstIndex(where: { $0.id == id }) else { return nil }
        let ready = preloaded.remove(at: index)
        return (ready.key, ready.image)
    }

    /// Lets go of the picture read ahead farthest from the open tab; false when none is held.
    func dropOnePreloaded() -> Bool {
        preloaded.popLast() != nil
    }

    /// A memory warning: the pictures read ahead of their cards go (they stay on disk).
    func relieveMemoryPressure() {
        stopPreloading()
        preloaded = []
    }

    /// The chat's tab closed, or its picture is of other looks than its card's now: the picture
    /// goes, on disk and here, and one waiting is never written.
    func closed(_ id: AgentCardPictureID) {
        writes.removeAll { $0.id == id }
        preloaded.removeAll { $0.id == id }
        missing.insert(id)
        store.remove(id)
    }
}
#endif
