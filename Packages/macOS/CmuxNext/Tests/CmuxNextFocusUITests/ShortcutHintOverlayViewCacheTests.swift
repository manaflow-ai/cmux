import AppKit
@testable import CmuxNextFocusUI
import Testing

@MainActor @Suite struct ShortcutHintOverlayViewCacheTests {
    @MainActor
    private final class ImmediateFader: ShortcutHintChipFading {
        func fadeIn(_ chips: [NSView], in overlay: NSView) {
            for chip in chips { chip.alphaValue = 1 }
        }

        func fadeOut(_ chips: [NSView], in overlay: NSView, completion: @escaping @MainActor @Sendable () -> Void) {
            completion()
        }
    }

    @Test func cachesChipFittingSizesAcrossTitlebarAndTargetRefreshes() {
        let overlay = ShortcutHintOverlayView(fader: ImmediateFader())
        overlay.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
        var chipMeasures = 0
        overlay.onMeasureChipSize = { chipMeasures += 1 }

        // Titlebar chips are measured once per unique (text, size) instead of twice across layout passes.
        overlay.hints = [
            .init(text: "⌘[", rect: CGRect(x: 100, y: 360, width: 28, height: 24), row: .titlebar),
            .init(text: "⌘]", rect: CGRect(x: 160, y: 360, width: 28, height: 24), row: .titlebar),
            .init(text: "⌘1", rect: CGRect(x: 20, y: 200, width: 180, height: 24), row: .target),
        ]
        #expect(chipMeasures == 3)

        // Moving target rects with the same hint labels reuses all cached chip sizes.
        overlay.hints = [
            .init(text: "⌘[", rect: CGRect(x: 120, y: 360, width: 28, height: 24), row: .titlebar),
            .init(text: "⌘]", rect: CGRect(x: 180, y: 360, width: 28, height: 24), row: .titlebar),
            .init(text: "⌘1", rect: CGRect(x: 20, y: 240, width: 180, height: 24), row: .target),
        ]
        #expect(chipMeasures == 3)

        // Introducing a new shortcut label measures only the new entry.
        overlay.hints = [
            .init(text: "⌘[", rect: CGRect(x: 120, y: 360, width: 28, height: 24), row: .titlebar),
            .init(text: "⌘2", rect: CGRect(x: 20, y: 240, width: 180, height: 24), row: .target),
        ]
        #expect(chipMeasures == 4)
    }

    @Test func evictsOldestChipSizesFIFOInsteadOfWipingCache() {
        let overlay = ShortcutHintOverlayView(fader: ImmediateFader())
        overlay.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
        var chipMeasures = 0
        overlay.onMeasureChipSize = { chipMeasures += 1 }

        let total = ShortcutHintOverlayView.chipSizeCacheLimit + 4
        for i in 0..<total {
            overlay.hints = [.init(text: "K\(i)", rect: CGRect(x: 20, y: 200, width: 120, height: 24), row: .target)]
        }
        #expect(chipMeasures == total)

        // Entries inserted before the cap (K4..K63) stay warm across FIFO eviction, which a full removeAll() wipe would drop.
        overlay.hints = [
            .init(text: "K4", rect: CGRect(x: 40, y: 200, width: 120, height: 24), row: .target),
            .init(text: "K\(ShortcutHintOverlayView.chipSizeCacheLimit - 1)", rect: CGRect(x: 40, y: 240, width: 120, height: 24), row: .target),
            .init(text: "K\(total - 1)", rect: CGRect(x: 40, y: 280, width: 120, height: 24), row: .target),
        ]
        #expect(chipMeasures == total)

        // Oldest entry was evicted FIFO.
        overlay.hints = [.init(text: "K0", rect: CGRect(x: 40, y: 200, width: 120, height: 24), row: .target)]
        #expect(chipMeasures == total + 1)
    }
}
