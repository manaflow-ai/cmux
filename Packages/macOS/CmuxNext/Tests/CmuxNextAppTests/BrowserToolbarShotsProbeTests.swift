import AppKit
@testable import CmuxNextApp
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Foundation
import Testing

/// Trial only, never merged: a browser shown before its pane has a size, drawn with the layout the base makes and with the fix.
@MainActor @Suite(.serialized, .closesItsWindows) struct BrowserToolbarShotsProbeTests {
    @Test(arguments: ["1", "0"]) func shot(_ early: String) throws {
        setenv("PROBE_EARLY", early, 1)
        defer { unsetenv("PROBE_EARLY") }
        let bench = BrowserChromeLayoutAfterPlacementTests.Bench(.exact)
        defer { bench.tearDown() }
        let parent = NSView(frame: bench.root.bounds)
        bench.root.addSubview(parent)
        bench.window.orderFrontRegardless()
        parent.addSubview(bench.pane)
        bench.pane.show(bench.chrome)
        print("PROBE early=\(early) joined: toolbar \(bench.chrome.toolbar.frame) page \(bench.chrome.contentContainer.frame) chrome \(bench.chrome.frame)")
        bench.pane.frame = BrowserChromeLayoutAfterPlacementTests.paneFrame
        bench.window.layoutIfNeeded()
        print("PROBE early=\(early) placed: toolbar \(bench.chrome.toolbar.frame) page \(bench.chrome.contentContainer.frame) chrome \(bench.chrome.frame)")
        let out = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/browser-toolbar-shots")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let rep = try #require(bench.pane.bitmapImageRepForCachingDisplay(in: bench.pane.bounds))
        bench.pane.cacheDisplay(in: bench.pane.bounds, to: rep)
        try #require(rep.representation(using: .png, properties: [:])).write(to: out.appendingPathComponent(early == "1" ? "before.png" : "after.png"))
    }
}
