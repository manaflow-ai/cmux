import CoreGraphics
import Foundation
import Testing
@testable import CmuxMobileBrowserStream

/// Browser cards' pictures on disk (`BrowserCardStore`).
@Suite(.timeLimit(.minutes(2))) struct BrowserCardStoreTests {
    static func picture(width: Int = 40, height: Int = 72, gray: CGFloat = 0.5) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(gray: gray, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    static func folder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("browser-cards-\(UUID().uuidString)", isDirectory: true)
    }

    private func key(_ tab: String, account: String = "acct", mac: String = "mac", kind: BrowserCardKey.Kind = .stream,
                     width: Int = 402, scale: Double = 2) -> BrowserCardKey {
        BrowserCardKey(accountID: account, macID: mac, tabID: tab, kind: kind, width: width, scale: scale)
    }

    private func load(_ store: BrowserCardStore, _ key: BrowserCardKey) async -> (CGImage?, BrowserCardStore.Info?) {
        await withCheckedContinuation { continuation in
            store.load(key) { image, info in
                nonisolated(unsafe) let result = (image, info)
                continuation.resume(returning: result)
            }
        }
    }

    @Test func aSavedPictureComesBackWithWhatItShows() async {
        let store = BrowserCardStore(directory: Self.folder())
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let info = BrowserCardStore.Info(source: "https://example.com/", page: "https://example.com/home", takenAt: 1234,
                                         background: "#ffffff", own: false)
        store.save(Self.picture(), info: info, for: key("tab_a"))
        let (image, loaded) = await load(store, key("tab_a"))
        #expect(image?.width == 40)
        #expect(image?.height == 72)
        #expect(loaded == info)
        // One compressed file for the key.
        #expect((try? FileManager.default.contentsOfDirectory(atPath: store.directory.path))?.count == 1)
    }

    @Test func aPictureIsKeptPerAccountMacTabKindAndPageSize() async {
        let store = BrowserCardStore(directory: Self.folder())
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let info = BrowserCardStore.Info(source: nil, page: nil, takenAt: 1)
        store.save(Self.picture(), info: info, for: key("tab_a"))
        for other in [key("tab_b"), key("tab_a", account: "other"), key("tab_a", mac: "mac2"), key("tab_a", kind: .phone),
                      key("tab_a", width: 430), key("tab_a", scale: 3)] {
            #expect(await load(store, other).0 == nil, "\(other)")
        }
        // Ids that would run together as plain text stay apart.
        #expect(key("a-b", mac: "c").fileName != key("b", mac: "c-a").fileName)
        #expect(await load(store, key("tab_a")).0 != nil)
    }

    @Test func aNewPictureReplacesTheOneBefore() async {
        let store = BrowserCardStore(directory: Self.folder())
        defer { try? FileManager.default.removeItem(at: store.directory) }
        store.save(Self.picture(width: 40), info: .init(source: nil, page: nil, takenAt: 1), for: key("tab_a"))
        store.save(Self.picture(width: 80), info: .init(source: nil, page: nil, takenAt: 2), for: key("tab_a"))
        let (image, info) = await load(store, key("tab_a"))
        #expect(image?.width == 80)
        #expect(info?.takenAt == 2)
        #expect((try? FileManager.default.contentsOfDirectory(atPath: store.directory.path))?.count == 1)
    }

    @Test func aClosedTabsPicturesGoAtEverySizeAndASaveBeforeTheRemovalNeverLandsAfterIt() async {
        let store = BrowserCardStore(directory: Self.folder())
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let info = BrowserCardStore.Info(source: nil, page: nil, takenAt: 1)
        store.save(Self.picture(), info: info, for: key("tab_a"))
        store.save(Self.picture(), info: info, for: key("tab_a", width: 430))
        store.save(Self.picture(), info: info, for: key("tab_a", kind: .phone, scale: 3))
        store.save(Self.picture(), info: info, for: key("tab_b"))
        store.remove(accountID: "acct", macID: "mac", tabID: "tab_a")
        #expect(await load(store, key("tab_a")).0 == nil)
        #expect(await load(store, key("tab_a", width: 430)).0 == nil)
        #expect(await load(store, key("tab_a", kind: .phone, scale: 3)).0 == nil)
        #expect(await load(store, key("tab_b")).0 != nil, "another tab's picture stays")
    }

    @Test func theFolderIsBoundedTheOldestPicturesGoFirst() async throws {
        let store = BrowserCardStore(directory: Self.folder(), limits: .init(files: 3, bytes: 64 << 20))
        defer { try? FileManager.default.removeItem(at: store.directory) }
        for n in 0..<5 {
            store.save(Self.picture(), info: .init(source: nil, page: nil, takenAt: Double(n)), for: key("tab_\(n)"))
            store.flush()
            // File dates tell the pictures' ages apart.
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1000 + Double(n))],
                                                  ofItemAtPath: store.url(for: key("tab_\(n)")).path)
        }
        store.save(Self.picture(), info: .init(source: nil, page: nil, takenAt: 9), for: key("tab_new"))
        store.flush()
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: store.directory.path))
        #expect(names.count == 3)
        #expect(names.contains(key("tab_new").fileName))
        #expect(names.contains(key("tab_4").fileName))
        #expect(!names.contains(key("tab_0").fileName))
    }

    @Test func aByteLimitRemovesTheOldestToo() async throws {
        let store = BrowserCardStore(directory: Self.folder(), limits: .init(files: 100, bytes: 1))
        defer { try? FileManager.default.removeItem(at: store.directory) }
        store.save(Self.picture(), info: .init(source: nil, page: nil, takenAt: 1), for: key("tab_a"))
        store.flush()
        // Even the newest is over one byte: nothing over the limit is kept.
        #expect((try FileManager.default.contentsOfDirectory(atPath: store.directory.path)).isEmpty)
    }

    @Test func aDamagedFileReadsAsNoPicture() async throws {
        let store = BrowserCardStore(directory: Self.folder())
        defer { try? FileManager.default.removeItem(at: store.directory) }
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        try Data([0, 5, 1, 2]).write(to: store.url(for: key("tab_a")))
        #expect(await load(store, key("tab_a")).0 == nil)
        #expect(BrowserCardStore.decode(Data()) == nil)
    }
}
