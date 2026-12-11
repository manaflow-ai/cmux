#if os(iOS)
import CmuxMobileMarkdown
import ObjectiveC
import UIKit

/// What a native row's layout is made of, kept by what it was made from: a piece of inline
/// markdown as attributed text, and that text's measured sizes and line counts.
///
/// An answer's last block is laid out again for every stretch of text that streams in. Without
/// this, a 300-row table parsed, measured and counted the lines of every one of its cells each
/// time, a list every item, and one stall on a phone was 100 to 230 ms (Aziz's iPhone 16 Plus,
/// 2026-12-07: `ChatInlineText.make`, `ChatNativeLayout.lineCount` and `tableLayout` under
/// `ChatTranscriptList.reload`). With it, the cells and items that did not change are found.
///
/// Layouts are made on the main thread and off it at once: every store here is safe from any thread.
enum ChatLayoutCache {
    /// Inline text longer than this (UTF-8 bytes) is not kept by itself: a paragraph that streams
    /// in is a new text each time, and the block's own entry covers a long one that is done.
    static let textLimit = 4096

    // concurrency-allow: NSCache is documented thread-safe; layouts are made off the main thread.
    nonisolated(unsafe) private static let texts: NSCache<TextKey, NSAttributedString> = {
        let cache = NSCache<TextKey, NSAttributedString>()
        cache.countLimit = 4000
        cache.totalCostLimit = 600_000
        return cache
    }()
    // concurrency-allow: the address is the key of an associated object, never read or written.
    nonisolated(unsafe) private static let sizesKey = UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1)
    /// Inline texts built, and those found built (tests, and the scroll bench's counts).
    static let textsBuilt = Tally()
    static let textsFound = Tally()

    // generic-class-allow: a count read and raised from any thread, each time under its lock.
    final class Tally: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        var value: Int {
            lock.lock()
            defer { lock.unlock() }
            return count
        }

        func add() {
            lock.lock()
            count += 1
            lock.unlock()
        }
    }

    // MARK: Inline text

    /// The text `make` builds from `source`, built once for the same source, font, color and
    /// paragraph style. `plain`: the source is drawn as it is (a list marker), not as markdown.
    static func text(_ source: String, font: UIFont, color: UIColor, paragraph: NSParagraphStyle?, plain: Bool,
                     make: () -> NSAttributedString) -> NSAttributedString {
        guard source.utf8.count <= textLimit else { return make() }
        let key = TextKey(source: source, font: font, color: color, paragraph: paragraph, plain: plain)
        if let hit = texts.object(forKey: key) {
            textsFound.add()
            return hit
        }
        textsBuilt.add()
        // A copy that cannot change: it is read from several threads at once.
        let made = NSAttributedString(attributedString: make())
        objc_setAssociatedObject(made, sizesKey, Sizes(), .OBJC_ASSOCIATION_RETAIN)
        texts.setObject(made, forKey: key, cost: made.length + 64)
        return made
    }

    /// The sizes measured for `text` so far, when it is a kept text.
    static func sizes(of text: NSAttributedString) -> Sizes? {
        objc_getAssociatedObject(text, sizesKey) as? Sizes
    }

    // generic-class-allow: a key of a cache read from any thread; it never changes once made.
    private final class TextKey: NSObject {
        let source: String
        let font: UIFont
        let color: UIColor
        let paragraph: NSParagraphStyle?
        let plain: Bool
        private let hashed: Int

        init(source: String, font: UIFont, color: UIColor, paragraph: NSParagraphStyle?, plain: Bool) {
            self.source = source
            self.font = font
            self.color = color
            self.paragraph = paragraph?.copy() as? NSParagraphStyle
            self.plain = plain
            var hasher = Hasher()
            hasher.combine(source)
            hasher.combine(font.pointSize)
            hasher.combine(plain)
            hashed = hasher.finalize()
        }

        override var hash: Int { hashed }

        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? TextKey, hashed == other.hashed, plain == other.plain, source == other.source else { return false }
            return font == other.font && color == other.color && paragraph == other.paragraph
        }
    }

    /// One text's measured sizes and line counts, by the width it was measured at.
    // generic-class-allow: read and written from any thread, each time under its lock.
    final class Sizes: @unchecked Sendable {
        private struct Key: Hashable {
            var width: CGFloat
            var leading: Bool
        }

        private let lock = NSLock()
        private var sizes: [Key: CGSize] = [:]
        private var lines: [CGFloat: Int] = [:]

        func size(width: CGFloat, leading: Bool, make: () -> CGSize) -> CGSize {
            let key = Key(width: width, leading: leading)
            lock.lock()
            let hit = sizes[key]
            lock.unlock()
            if let hit { return hit }
            let made = make()
            lock.lock()
            // A text is measured at a width or two; a list that changed its width starts over.
            if sizes.count >= 8 { sizes.removeAll(keepingCapacity: true) }
            sizes[key] = made
            lock.unlock()
            return made
        }

        func lineCount(width: CGFloat, make: () -> Int) -> Int {
            lock.lock()
            let hit = lines[width]
            lock.unlock()
            if let hit { return hit }
            let made = make()
            lock.lock()
            if lines.count >= 8 { lines.removeAll(keepingCapacity: true) }
            lines[width] = made
            lock.unlock()
            return made
        }
    }
}
#endif
