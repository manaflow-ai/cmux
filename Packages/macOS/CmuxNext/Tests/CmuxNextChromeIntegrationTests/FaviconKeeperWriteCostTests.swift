import AppKit
import CmuxNextBrowser
@testable import CmuxNextFavicons
import CmuxNextTabs
import Foundation
import ImageIO
import Testing

/// Keeping an origin's icon costs the disk at most one write per window, whatever the render rate
/// (cmux#74402). Two GitHub tabs with different icons (a PR open, another merged) each keep theirs at
/// every read, so github.com's kept icon flipped at render rate; each flip was a detached task that
/// encoded a PNG and wrote it atomically, and on a Mac at 100% CPU a dozen of them held the
/// cooperative pool in `rename` and `mkdir`. Writes are counted, not timed.
@MainActor @Suite struct FaviconKeeperWriteCostTests {
    static let github = "https://github.com"

    private static func icon(_ shade: UInt8) -> TabImage {
        let context = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: CGFloat(shade) / 255, green: 0.2, blue: 0.4, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        return TabImage(context.makeImage()!)
    }

    private static func tempDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("favicon-cost-\(UUID().uuidString)", isDirectory: true)
    }

    private static func files(in directory: URL) -> [URL] {
        let folder = directory.appendingPathComponent(BrowserProfileID.default.rawValue.uuidString, isDirectory: true)
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).map { folder.appendingPathComponent($0) }
    }

    @Test func twoTabsOfOneSiteFlippingItsIconAtRenderRateWriteOnce() async throws {
        let directory = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let keeper = OriginFaviconKeeper(directory: directory, persistWindow: 60)
        let open = Self.icon(40), merged = Self.icon(220)
        // 1,000 renders of two rows, each row keeping its own tab's icon for the origin.
        for _ in 0..<1_000 {
            _ = keeper.face(fresh: open, origin: Self.github, profile: .default, persist: true)
            _ = keeper.face(fresh: merged, origin: Self.github, profile: .default, persist: true)
        }
        await keeper.settled()
        #expect(keeper.diskWrites == 1, "one write for the burst, not one per flip")
        let written = try #require(Self.files(in: directory).first)
        // The file's bytes are the keeper's encode of the newest icon. A decoded file encodes again with the sRGB and
        // EXIF chunks ImageIO adds on read, so it is compared as written, not decoded and encoded again.
        let onDisk = try Data(contentsOf: written)
        #expect(onDisk == PersistedFavicons.png(merged.cgImage), "the newest icon is the one on disk")
        #expect(onDisk != PersistedFavicons.png(open.cgImage), "the older icon is the one on disk")
    }

    @Test func anIconAlreadyOnDiskIsNotWrittenAgain() async {
        let directory = Self.tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let keeper = OriginFaviconKeeper(directory: directory, persistWindow: 0.01)
        _ = keeper.face(fresh: Self.icon(40), origin: Self.github, profile: .default, persist: true)
        await keeper.settled()
        // The same pixels again, as a new image (a reload hands the page a new icon object).
        _ = keeper.face(fresh: Self.icon(40), origin: Self.github, profile: .default, persist: true)
        await keeper.settled()
        #expect(keeper.diskWrites == 1)
        _ = keeper.face(fresh: Self.icon(90), origin: Self.github, profile: .default, persist: true)
        await keeper.settled()
        #expect(keeper.diskWrites == 2, "a new icon still reaches the disk")
    }
}
