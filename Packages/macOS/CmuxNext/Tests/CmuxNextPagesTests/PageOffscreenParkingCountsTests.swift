@testable import CmuxNextPages
import AppKit
import CmuxNextPagesTestSupport
import CmuxNextTestSupport
import Foundation
import Testing

/// What a page out of sight costs, by count (``PageOffscreenParking/Counts``; `debug.new_tab state` gives them as
/// `parked`): the layouts of a parked page and the times it tells Chromium to show or hide it. A parked Chromium page
/// is shown for each frame it draws out of sight and hidden again, and each of the two unhides or hides its view and
/// child window on the main thread (the stall owner `NewTabSparePool.fit` of the scroll lane, 2026-12-08). These
/// counts are what the spare pool's tests and the bench probe read, so they must see every such layout and flip:
/// a resize is one layout and a show and a hide, a picture is a show and a hide, and a fit at the same size is none.
@MainActor @Suite(.closesItsWindows)
struct PageOffscreenParkingCountsTests {
    private let root: URL
    private let descriptor = PageDescriptor(id: "test.parked-counts", resource: "parked-counts", namespaces: [])

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("page-parked-counts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("<!doctype html><title>Page</title>".utf8).write(to: root.appendingPathComponent("index.html"))
    }

    private static func settles(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<300 where !condition() {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    /// How often what Chromium was told changed from `index` on (the same word again is no flip).
    private static func flips(_ told: [Bool], from index: Int) -> Int {
        var last = index > 0 ? told[index - 1] : false, count = 0
        for word in told.dropFirst(index) where word != last { (last, count) = (word, count + 1) }
        return count
    }

    @Test func aParkedResizeIsOneLayoutAndAShowAndAHideAndAFitAtTheSameSizeIsNone() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let hosting = FakeChromiumHosting()
        let view = try #require(PageWebView(descriptor: descriptor, root: root, routes: [], route: "#/start", chromium: hosting))
        view.chromiumClock = PageTestClock.never
        await view.chromiumStart?.value
        let page = try #require(hosting.made.first)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { view.close(); window.close() }
        let host = try #require(window.contentView)
        let parking = PageOffscreenParking()
        host.addSubview(parking)
        parking.fit(to: NSSize(width: 400, height: 300))
        view.frame = parking.bounds
        parking.addSubview(view)
        view.layoutSubtreeIfNeeded()
        let painted: Bool? = await PageTestWait.value("paint") { done in
            view.whenPainted { done(true) }
            page.onEvent?(.devTools(FakeChromiumPage.bindingCall(["name": PagePaintProbe.handlerName, "body": 5])))
        }
        #expect(painted == true)
        #expect(await Self.settles { page.visibility.last == false }, "setup: drawn at its parked size, the page is hidden")

        // A fit at the size it has: no layout of the page, no word to Chromium.
        var before = parking.counts
        var told = page.visibility.count
        parking.fit(to: NSSize(width: 400, height: 300))
        #expect(parking.counts.fits == before.fits + 1 && parking.counts.resizes == before.resizes && parking.counts.pagesResized == before.pagesResized)
        #expect(parking.counts.pageLayouts == before.pageLayouts && parking.counts.visibilityFlips == before.visibilityFlips,
                "a fit at the same size cost \(parking.counts) after \(before)")
        #expect(page.visibility.count == told)

        // A resize out of sight: one layout of the page, shown for its frame, hidden again.
        before = parking.counts
        told = page.visibility.count
        parking.fit(to: NSSize(width: 500, height: 300))
        #expect(await Self.settles { page.visibility.last == false && page.visibility.count >= told + 2 })
        #expect(parking.counts.resizes == before.resizes + 1 && parking.counts.pagesResized == before.pagesResized + 1)
        #expect(parking.counts.pageLayouts == before.pageLayouts + 1, "a parked resize is one layout of the page: \(parking.counts) after \(before)")
        #expect(parking.counts.visibilityFlips == before.visibilityFlips + 2 && parking.counts.hides == before.hides + 1
                    && Self.flips(page.visibility, from: told) == 2,
                "a parked resize is a show and a hide: \(parking.counts) after \(before), Chromium was told \(page.visibility.dropFirst(told))")

        // A picture of it (a spare's cover): a show and a hide, no layout.
        before = parking.counts
        told = page.visibility.count
        _ = await view.snapshot()
        #expect(await Self.settles { page.visibility.last == false && page.visibility.count >= told + 2 })
        #expect(parking.counts.pageLayouts == before.pageLayouts && parking.counts.visibilityFlips == before.visibilityFlips + 2
                    && Self.flips(page.visibility, from: told) == 2,
                "a picture of a parked page is a show and a hide: \(parking.counts) after \(before), Chromium was told \(page.visibility.dropFirst(told))")
    }
}
