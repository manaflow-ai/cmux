#if os(iOS)
@preconcurrency import CmuxMetalListCore
import CoreText
import Foundation
import Testing
import UIKit

/// A fallback font's first glyph opens the font: drawn first on the main thread, as the atlas rasterized it mid-fling,
/// the frame waited 40 to 46 ms off the CPU (the n500 and n5000 fling benches at bc5623db). The list opens each font
/// it meets, and the emoji and CJK fonts a name may fall back to, off the main thread first.
@Suite(.serialized) struct WorkspacesMetalFontWarmTests {
    final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var names: [String] = []
        private var onMain = false
        func add(_ name: String) {
            lock.lock()
            names.append(name)
            onMain = onMain || Thread.isMainThread
            lock.unlock()
        }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return names }
        var anyOnMain: Bool { lock.lock(); defer { lock.unlock() }; return onMain }
    }

    private func makeWarmer(_ queue: DispatchQueue, _ seen: Seen) -> ListFontWarmer {
        let warmer = ListFontWarmer(queue: queue)
        warmer.onWarmed = { seen.add($0) }
        return warmer
    }

    @Test func aFontALineMeetsFirstIsOpenedOnceOffTheMainThread() {
        let queue = DispatchQueue(label: "test.font-warm")
        let seen = Seen()
        let fonts = ListFontRegistry()
        fonts.warmer = makeWarmer(queue, seen)
        let base = UIFont.systemFont(ofSize: 15) as CTFont
        _ = ListTextLine.make("Ship \u{1F680} \u{4FEE}\u{6B63}", font: base, fonts: fonts)
        _ = ListTextLine.make("Again \u{1F680} \u{4FEE}\u{6B63}", font: base, fonts: fonts)
        queue.sync {}
        let names = seen.all
        #expect(names.filter { $0.contains("AppleColorEmoji") }.count == 1, "the emoji font warmed once: \(names)")
        #expect(names.count == Set(names).count, "each font warmed once: \(names)")
        #expect(names.count >= 3, "the system font, the emoji font and a CJK font: \(names)")
        #expect(!seen.anyOnMain, "warmed off the main thread")
    }

    @Test func theListOpensTheEmojiAndCJKFallbacksAtItsCreationOffTheMainThread() {
        let queue = DispatchQueue(label: "test.font-warm.fallbacks")
        let seen = Seen()
        let fallbacks = makeWarmer(queue, seen)
        fallbacks.warmFallbacks(for: UIFont.preferredFont(forTextStyle: .body) as CTFont)
        // Found on the queue, then each drawn there: two turns of it.
        queue.sync {}
        queue.sync {}
        let names = seen.all
        #expect(names.contains { $0.contains("AppleColorEmoji") }, "the emoji font: \(names)")
        #expect(names.count >= 2, "emoji and a CJK font (Chinese, Japanese and Korean may share one): \(names)")
        #expect(!seen.anyOnMain, "warmed off the main thread")
        // A second list warms nothing again: the fonts are open for the process.
        let before = seen.all.count
        fallbacks.warmFallbacks(for: UIFont.preferredFont(forTextStyle: .body) as CTFont)
        queue.sync {}
        queue.sync {}
        #expect(seen.all.count == before)
    }
}
#endif
