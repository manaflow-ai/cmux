import CmuxNextBrowser
import CmuxNextCompat
@testable import CmuxNextFavicons
@testable import CmuxNextSidebar
import CmuxNextTabs
import CoreGraphics
import Foundation
import Observation
import Testing

/// 2026-12-04, sidebar row flush by symbol: the favicon of a page row whose origin's icon was not in memory named its
/// stored file (a hash of the origin) on the main thread, inside the flush, and a landed icon moved one counter that
/// every row with a missing icon read, so each landed icon mapped all of them again. A row now reads memory only: a
/// miss starts that origin's one disk read off the main thread, and the icon that lands wakes the rows of that origin
/// alone. A person may see a row's icon a frame or a few later the first time after launch; never another origin's.
///
/// Rows through a `SidebarRowFeed` whose frames run by hand, each reading its origin's kept icon from an
/// `OriginFaviconKeeper` whose file reader is counted (which file, on which thread): origin 0 has a stored icon,
/// every other origin none.
@MainActor @Suite(.serialized) struct SidebarFaviconDiskReadTests {
    /// The file reads the keeper made: the file and whether it ran on the main thread.
    nonisolated final class Reads: Sendable {
        private let reads = Mutex<[(file: String, main: Bool)]>([])
        var all: [(file: String, main: Bool)] { reads.withLock { $0 } }
        func record(_ file: URL) { reads.withLock { $0.append((file.lastPathComponent, Thread.isMainThread)) } }
    }

    static let rows = 40
    static func origin(_ i: Int) -> String { "https://site-\(i).example" }

    @Test(.timeLimit(.minutes(1)))
    func aStoredIconLoadsOffTheMainThreadAndMapsOnlyItsRow() async throws {
        let directory = URL(fileURLWithPath: "/nonexistent-favicon-store", isDirectory: true)
        let stored = try #require(Self.image())
        let storedFile = OriginFaviconKeeper.file(in: directory, profile: .default, origin: Self.origin(0)).lastPathComponent
        let reads = Reads()
        let keeper = OriginFaviconKeeper(directory: directory, readFile: { file in
            reads.record(file)
            return file.lastPathComponent == storedFile ? stored : nil
        })
        final class Frames { var work: [@MainActor @Sendable () -> Void] = [] }
        let frames = Frames()
        let feed = SidebarRowFeed(schedule: { frames.work.append($0) })
        defer { feed.reset() }
        var shown: [WorkspaceID: SidebarWorkspace] = [:]
        feed.onChange = { rows in for row in rows { shown[row.id] = row } }
        func frame() {
            let work = frames.work
            frames.work.removeAll()
            work.forEach { $0() }
        }
        /// One pass naming every row; `inputs` changed maps every row again.
        func pass(inputs: Int) {
            feed.beginPass(inputs: inputs)
            let rows = (0..<Self.rows).map { i in
                let id = WorkspaceID("w\(i)")
                return feed.row(id, machine: .local) {
                    let icon = keeper.kept(origin: Self.origin(i), profile: .default)
                    return SidebarWorkspace(id: id, machineID: .local, title: "Row \(i)",
                                            icon: icon.map { .favicon(SidebarFavicon($0.cgImage)) })
                }
            }
            let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
            for row in feed.fill([SidebarSection(kind: .machine(machine), nodes: rows.map(SidebarNode.workspace))]).flatMap(\.workspaces) {
                shown[row.id] = row
            }
        }

        pass(inputs: 0)
        #expect(shown[WorkspaceID("w0")]?.icon == nil, "the first map has no icon yet: the file is not read in it")
        await keeper.settled()
        #expect(reads.all.count == Self.rows, "one read per origin: \(reads.all.count)")
        #expect(reads.all.allSatisfy { !$0.main }, "a file was read on the main thread")

        _ = SidebarPerfCounters.report(reset: true)
        frame()
        let landed = SidebarPerfCounters.report(reset: true)
        print("SIDEBAR-FAVICON-DISK rows=\(Self.rows) reads=\(reads.all.count) maps after landing=\(landed["row_maps"] ?? 0)")
        #expect(landed["row_maps"] == 1, "the landed icon mapped \(landed["row_maps"] ?? 0) rows")
        #expect(shown[WorkspaceID("w0")]?.icon == .favicon(SidebarFavicon(stored)), "the row of the stored icon does not show it")
        #expect(shown[WorkspaceID("w1")]?.icon == nil, "a row of another origin got an icon")

        // Every row mapped again (new pass inputs): an origin with no file is not asked again.
        pass(inputs: 1)
        await keeper.settled()
        #expect(reads.all.count == Self.rows, "an origin with no file was asked again: \(reads.all.count) reads")
        #expect(shown[WorkspaceID("w0")]?.icon == .favicon(SidebarFavicon(stored)))
    }

    /// Counts the wakes of one-shot trackings, on the main actor after the write that fired them.
    @MainActor final class Wakes {
        var count = 0
        func watch(_ read: () -> Void) {
            withObservationTracking { read() } onChange: { Task { @MainActor in self.count += 1 } }
        }
    }

    static func turns() async {
        for _ in 0..<8 { await Task.yield() }
    }

    /// The rule: a row that read a miss for an origin wakes when an icon for that origin comes into memory, whatever
    /// put it there. A fresh icon of another tab of the origin, kept while the origin's disk read is in flight (the
    /// fresh one wins) or after a disk read that found no file, woke no row that missed: a hibernated or restored tab
    /// with no icon address of its own kept the globe.
    @Test(.timeLimit(.minutes(1)))
    func aRowThatMissedWakesForAnyIconOfItsOrigin() async throws {
        let directory = URL(fileURLWithPath: "/nonexistent-favicon-store", isDirectory: true)
        let stored = try #require(Self.image()), freshImage = try #require(Self.image())
        let storedFile = OriginFaviconKeeper.file(in: directory, profile: .default, origin: Self.origin(0)).lastPathComponent
        let keeper = OriginFaviconKeeper(directory: directory, readFile: { $0.lastPathComponent == storedFile ? stored : nil })
        let fresh = TabImage(freshImage)

        // Before: a fresh icon kept before any read is the answer, with no disk read to wait for.
        keeper.keep(fresh, origin: Self.origin(2), profile: .default, persist: false)
        #expect(keeper.kept(origin: Self.origin(2), profile: .default) === fresh)

        // During: the origin has a stored file, and a fresh icon is kept while its read is in flight.
        let during = Wakes()
        during.watch { _ = keeper.kept(origin: Self.origin(0), profile: .default) }
        keeper.keep(fresh, origin: Self.origin(0), profile: .default, persist: false)
        await keeper.settled()
        await Self.turns()
        #expect(during.count == 1, "the row that missed woke \(during.count) times for the fresh icon (want 1)")
        #expect(keeper.kept(origin: Self.origin(0), profile: .default) === fresh, "the stored icon won over the fresh one")

        // After a read that found no file: the next fresh icon of the origin wakes the row.
        let after = Wakes()
        after.watch { _ = keeper.kept(origin: Self.origin(1), profile: .default) }
        await keeper.settled()
        await Self.turns()
        #expect(after.count == 0, "a read with no file woke the row")
        keeper.keep(fresh, origin: Self.origin(1), profile: .default, persist: false)
        await Self.turns()
        #expect(after.count == 1, "the row that missed woke \(after.count) times for the fresh icon (want 1)")
        #expect(keeper.kept(origin: Self.origin(1), profile: .default) === fresh)

        // The disk read that lands wakes the row too.
        let lands = Wakes()
        let other = OriginFaviconKeeper(directory: directory, readFile: { $0.lastPathComponent == storedFile ? stored : nil })
        lands.watch { _ = other.kept(origin: Self.origin(0), profile: .default) }
        await other.settled()
        await Self.turns()
        #expect(lands.count == 1, "the landed icon woke the row \(lands.count) times (want 1)")
        #expect(other.kept(origin: Self.origin(0), profile: .default)?.cgImage === stored)
    }

    static func image() -> CGImage? {
        let context = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.setFillColor(red: 0.8, green: 0.2, blue: 0.4, alpha: 1)
        context?.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        return context?.makeImage()
    }
}
