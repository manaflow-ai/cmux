import AppKit
@testable import CmuxNextBrowser
import CmuxNextBrowserCore
import CoreGraphics
import Foundation
import Testing

@MainActor
@Suite
struct HibernatedBrowserTabSnapshotCacheTests {
    private static func makeSnapshot() throws -> CGImage {
        let context = try #require(CGContext(
            data: nil,
            width: 8,
            height: 8,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try #require(context.makeImage())
    }

    @Test func snapshotViewReusesWrappedImageAndSkipsIdenticalLayouts() throws {
        let first = try Self.makeSnapshot()
        let second = try Self.makeSnapshot()
        var current: CGImage? = first
        let tab = HibernatedBrowserTab(
            id: BrowserTabID(rawValue: "tab-1"),
            engine: .cef,
            profile: .default,
            state: BrowserTabState(url: URL(string: "https://example.com"), title: "Example"),
            favicon: nil,
            restoreState: .chromium("saved"),
            snapshot: { current }
        )

        #expect(tab.snapshotImageWrapCount == 1)
        tab.setContentVisible(true)
        tab.setContentVisible(true)
        #expect(tab.snapshotImageWrapCount == 1)

        tab.contentView.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        tab.contentView.layout()
        let afterFirstLayout = tab.snapshotLayoutApplyCount
        tab.contentView.layout()
        tab.contentView.layout()
        #expect(tab.snapshotLayoutApplyCount == afterFirstLayout)

        current = second
        tab.setContentVisible(true)
        #expect(tab.snapshotImageWrapCount == 2)
    }
}
