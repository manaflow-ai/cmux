import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import CmuxNextWakeups
import Foundation
import Testing

/// RFD 0082 path 1, open question "the last browser frame": during an update hand-off a browser pane keeps the old copy's
/// LAST painted frame on screen until its page paints (`BrowserHandoffStill`); the decision when the new window swaps in
/// is Rust's (`cmux-update-handoff-core` `drawn`, tests/rules.rs). Swift here: the still is taken from the last frame
/// the old copy saved, stays until the page paints, goes after its backstop, and a size or scale mismatch is logged.
@MainActor @Suite(.serialized, .closesItsWindows, .timeLimit(.minutes(1))) struct BrowserHandoffStillTests {
    private func pane() -> (BrowserChromeView, NSWindow) {
        let stand = DeferredBrowserTab(id: .random(), engine: .cef, url: URL(string: "https://example.com/"), title: "Page", restoresPage: true)
        let chrome = BrowserChromeView(tab: stand)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        chrome.frame = window.contentView!.bounds
        window.contentView!.addSubview(chrome)
        chrome.layoutSubtreeIfNeeded()
        return (chrome, window)
    }

    private func picture(width: Int, height: Int) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for index in 0..<200 {
            context.setFillColor(CGColor(red: CGFloat(index % 7) / 7, green: CGFloat(index % 11) / 11, blue: 0.5, alpha: 1))
            context.fill(CGRect(x: (index * 37) % width, y: (index * 53) % height, width: 5, height: 5))
        }
        return try #require(context.makeImage())
    }

    /// The picture of exactly the page area's size and scale: what the old copy saved from the pane's last frame.
    private func fitting(_ chrome: BrowserChromeView) throws -> CGImage {
        let area = chrome.contentContainer.bounds.size, scale = chrome.resolvedBackingScale
        return try picture(width: Int((area.width * scale).rounded()), height: Int((area.height * scale).rounded()))
    }

    private func store(_ image: CGImage, key: String) async throws -> (BrowserPageFrames, URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "handoff-still-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try #require(BrowserPageFrames.encoded(image))
        BrowserPageFrames.write(data, key: key, scale: 1, to: folder, capacity: 1 << 20)
        let frames = BrowserPageFrames(directory: folder)
        await frames.prefetch(on: BackgroundWork()).value
        return (frames, folder)
    }

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            try #require(ContinuousClock.now < deadline, "timed out")
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// (1) A browser pane gets a still taken from its last saved frame, before the old window goes.
    @Test func aBrowserPaneShowsItsLastSavedFrameAsAStill() async throws {
        let (chrome, window) = pane()
        defer { window.close() }
        let area = chrome.contentContainer.bounds.size, scale = chrome.resolvedBackingScale
        let image = try picture(width: Int((area.width * scale).rounded()), height: Int((area.height * scale).rounded()))
        let (frames, folder) = try await store(image, key: "tab_a")
        defer { try? FileManager.default.removeItem(at: folder) }
        var asked: Set<String> = [], logged: [String] = []
        #expect(!BrowserHandoffStill.pagePainted(chrome), "a page not yet started has not drawn")
        _ = BrowserHandoffStill.draws(in: chrome, key: "tab_a", pictures: frames, name: "browser p1", asked: &asked) { logged.append($0) }
        try await wait { BrowserHandoffStill.shown(in: chrome) != nil }
        let still = try #require(BrowserHandoffStill.shown(in: chrome))
        #expect(still.image.width == image.width && still.image.height == image.height, "the still is the saved frame")
        #expect(still.layer?.contents != nil)
        #expect(still.hitTest(NSPoint(x: 5, y: 5)) == nil, "a picture only: clicks reach the page")
        #expect(logged.isEmpty, "a fitting frame logs nothing")
        #expect(BrowserHandoffStill.draws(in: chrome, key: "tab_a", pictures: frames, name: "browser p1", asked: &asked) { logged.append($0) },
                "a pane with its still up counts as drawn")
    }

    /// (2) The still stays until the new pane's first frame, and goes then.
    @Test func theStillStaysUntilThePagePaintsAndGoesThen() async throws {
        let (chrome, window) = pane()
        defer { window.close() }
        let image = try fitting(chrome)
        #expect(BrowserHandoffStill.show(image, in: chrome))
        #expect(!BrowserHandoffStill.show(image, in: chrome), "one still per pane")
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(20))
            #expect(BrowserHandoffStill.shown(in: chrome) != nil, "no frame from the page yet: the last frame stays")
        }
        let engine = MockBrowserEngine()
        chrome.tab = engine.makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com/")))
        #expect(BrowserHandoffStill.pagePainted(chrome))
        try await wait { BrowserHandoffStill.shown(in: chrome) == nil }
    }

    /// (3, Swift side) A page that never paints: the still comes down at its backstop, never stuck (the swap itself, at the
    /// 5 s cap with the timeout named, is Rust's `drawn` and `UpdateHandoffArrival`'s log).
    @Test func aPageThatNeverPaintsLosesItsStillAtTheBackstop() async throws {
        let (chrome, window) = pane()
        defer { window.close() }
        var backstops = 0
        #expect(BrowserHandoffStill.show(try fitting(chrome), in: chrome, limit: .milliseconds(150)) { backstops += 1 })
        #expect(BrowserHandoffStill.shown(in: chrome) != nil)
        try await wait { BrowserHandoffStill.shown(in: chrome) == nil }
        #expect(backstops == 1, "the backstop is reported (a launch mark and a log line), once")
    }

    /// A page that paints in time takes its still down with no backstop report.
    @Test func aPageThatPaintsReportsNoBackstop() async throws {
        let (chrome, window) = pane()
        defer { window.close() }
        var backstops = 0
        #expect(BrowserHandoffStill.show(try fitting(chrome), in: chrome, limit: .milliseconds(300)) { backstops += 1 })
        let engine = MockBrowserEngine()
        chrome.tab = engine.makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com/")))
        try await wait { BrowserHandoffStill.shown(in: chrome) == nil }
        try await Task.sleep(for: .milliseconds(450))
        #expect(backstops == 0)
    }

    /// (4) A picture of another size or scale is not shown, and the mismatch is logged with both sizes.
    @Test func aMismatchedStillIsLoggedAndNotShown() async throws {
        let (chrome, window) = pane()
        defer { window.close() }
        let area = chrome.contentContainer.bounds.size, scale = chrome.resolvedBackingScale
        // Half the scale: the same points at 1x of a 2x pane (or a smaller image on a 1x one).
        let wrong = try picture(width: Int(area.width * scale / 2), height: Int(area.height * scale / 2))
        #expect(BrowserHandoffStill.mismatch(wrong, in: chrome) != nil)
        #expect(!BrowserHandoffStill.show(wrong, in: chrome))
        #expect(BrowserHandoffStill.shown(in: chrome) == nil)
        let (frames, folder) = try await store(wrong, key: "tab_b")
        defer { try? FileManager.default.removeItem(at: folder) }
        var asked: Set<String> = [], logged: [String] = [], marked: [String] = []
        _ = BrowserHandoffStill.draws(in: chrome, key: "tab_b", pictures: frames, name: "browser p2", asked: &asked,
                                      mark: { marked.append($0) }) { logged.append($0) }
        try await wait { !logged.isEmpty }
        #expect(logged.count == 1)
        #expect(logged[0].hasPrefix("still size mismatch browser p2 still=\(wrong.width)x\(wrong.height)px pane="), "\(logged)")
        #expect(BrowserHandoffStill.shown(in: chrome) == nil)
        // No saved picture at all is logged too.
        _ = BrowserHandoffStill.draws(in: chrome, key: "tab_none", pictures: frames, name: "browser p3", asked: &asked,
                                      mark: { marked.append($0) }) { logged.append($0) }
        try await wait { logged.count == 2 }
        #expect(logged[1] == "no still for browser p3")
        #expect(marked == [BrowserHandoffStill.mismatchMark, BrowserHandoffStill.noStillMark], "each is a launch mark the bench counts")
    }

    @Test func fitsWithinTwoPointsAtTheScale() throws {
        let image = try picture(width: 200, height: 100)
        #expect(BrowserHandoffStill.fits(image, in: CGSize(width: 100, height: 50), scale: 2))
        #expect(BrowserHandoffStill.fits(image, in: CGSize(width: 101.5, height: 51.5), scale: 2))
        #expect(!BrowserHandoffStill.fits(image, in: CGSize(width: 200, height: 100), scale: 2), "a 1x picture of a 2x pane")
        #expect(!BrowserHandoffStill.fits(image, in: CGSize(width: 100, height: 50), scale: 0))
    }
}
