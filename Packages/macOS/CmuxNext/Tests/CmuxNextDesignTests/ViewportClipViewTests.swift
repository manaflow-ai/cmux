import AppKit
@testable import CmuxNextDesign
import Foundation
import Testing

/// A list that draws only the rows in view hears each move of its clip view (``ViewportClipView``). AppKit's own
/// scrolls do not call `setBoundsOrigin(_:)` (macOS 27.0.1, measured 2026-12-05), so the notifications panel, the
/// popups, the sidebar's bands, the Mac screen and the chat's session info, which listened there, kept the rows of
/// where they had been: a scroll showed no new rows (NotificationsPanelReuse, NativePopupVisibleRows).
@MainActor
struct ViewportClipViewTests {
    /// The Sources folder of the CmuxNext package.
    private static let sources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources", isDirectory: true)

    /// Every way a clip view moves or resizes reaches its owner, once at least, with the new bounds.
    @Test func everyMoveAndResizeIsHeard() {
        let (scroll, clip) = Self.scrollView(ViewportClipView(frame: .zero))
        var heard: [NSRect] = []
        clip.onViewportChange = { [unowned clip] in heard.append(clip.bounds) }
        func expectHeard(_ how: String, _ check: (NSRect) -> Bool) {
            #expect(heard.last.map(check) == true, "\(how): heard \(heard)")
            heard = []
        }
        clip.scroll(to: NSPoint(x: 0, y: 400))
        expectHeard("scroll(to:)") { $0.minY == 400 }
        scroll.documentView?.scrollToVisible(NSRect(x: 0, y: 4_000, width: 10, height: 10))
        expectHeard("scrollToVisible") { $0.maxY >= 4_010 }
        scroll.documentView?.scroll(NSPoint(x: 0, y: 2_000))
        expectHeard("NSView.scroll(_:)") { $0.minY == 2_000 }
        clip.setBoundsOrigin(NSPoint(x: 0, y: 100))
        expectHeard("setBoundsOrigin") { $0.minY == 100 }
        clip.setFrameSize(NSSize(width: 200, height: 500))
        expectHeard("a resize") { $0.height == 500 }
        clip.setFrameSize(NSSize(width: 200, height: 500))
        #expect(heard.isEmpty, "the same size again: heard \(heard)")
        clip.setBoundsSize(NSSize(width: 100, height: 250))
        expectHeard("a magnification") { $0.height == 250 }
    }

    /// A popup's list hears each scroll through ``PopupClipView``, the highlight's `scrollToVisible` included.
    @Test func aPopupListHearsEveryScroll() throws {
        let (_, clip) = Self.scrollView(PopupClipView(frame: .zero))
        let list = try #require(clip.documentView as? ScrollFollower)
        list.told = 0
        clip.scroll(to: NSPoint(x: 0, y: 400))
        #expect(list.told > 0 && list.shown.minY == 400, "a scroll(to:) told the list \(list.told) times, it shows \(list.shown)")
        list.told = 0
        list.scrollToVisible(NSRect(x: 0, y: 4_000, width: 10, height: 10))
        #expect(list.told > 0 && list.shown.maxY >= 4_010, "a scrollToVisible told the list \(list.told) times, it shows \(list.shown)")
    }

    /// No clip view hears its moves in `setBoundsOrigin(_:)` alone, which AppKit's scrolls skip: each derives from
    /// ``ViewportClipView`` and overrides ``ViewportClipView/viewportDidChange()``.
    @Test func noClipViewListensInSetBoundsOrigin() throws {
        let files = try #require(FileManager.default.enumerator(at: Self.sources, includingPropertiesForKeys: nil))
        var found: [String] = []
        for case let url as URL in files where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            let path = url.path.replacingOccurrences(of: Self.sources.path + "/", with: "")
            guard text.contains("func setBoundsOrigin("), path != "CmuxNextDesign/ViewportClipView.swift" else { continue }
            found.append(path)
        }
        #expect(found.isEmpty, "these override setBoundsOrigin(_:), which a wheel or scroll(to:) never calls; derive from ViewportClipView: \(found)")
    }

    /// A 200 x 300 scroll view over a 5,000 pt flipped list, its clip `clip`.
    private static func scrollView<Clip: NSClipView>(_ clip: Clip) -> (NSScrollView, Clip) {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 300))
        scroll.contentView = clip
        scroll.documentView = ScrollFollower(frame: NSRect(x: 0, y: 0, width: 200, height: 5_000))
        return (scroll, clip)
    }
}

/// A list that counts what its popup clip view tells it.
@MainActor private final class ScrollFollower: NSView, PopupViewportFollowing {
    var told = 0
    private(set) var shown: NSRect = .zero
    nonisolated override var isFlipped: Bool { true }
    func viewportDidChange() {
        told += 1
        shown = visibleRect
    }
}
