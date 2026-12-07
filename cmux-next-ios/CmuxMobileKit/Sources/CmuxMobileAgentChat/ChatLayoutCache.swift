#if os(iOS)
import CmuxMobileMarkdown
import ObjectiveC
import UIKit

/// What a native row's layout is made of, kept by what it was made from: a piece of inline
/// markdown as attributed text, that text's measured sizes, and a whole block's layout.
///
/// An answer's last block is laid out again for every stretch of text that streams in. Without
/// this, a 300-row table parsed, measured and counted the lines of every one of its cells each
/// time, a list every item, and one stall on a phone was 100 to 230 ms (Aziz's iPhone 16 Plus,
/// 2026-12-07: `ChatInlineText.make`, `ChatNativeLayout.lineCount` and `tableLayout` under
/// `ChatTranscriptList.reload`). With it, the cells and items that did not change are found, and
/// a block that scrolls back in after its row's layout was let go is found whole.
///
/// Layouts are made on the main thread and off it at once: every store here is safe from any thread.
enum ChatLayoutCache {
    /// Inline text longer than this (UTF-8 bytes) is not kept by itself: a paragraph that streams
    /// in is a new text each time, and the block's own entry covers a long one that is done.
    static let textLimit = 4096
    /// A block larger than this (characters, about) is not kept: its layout is megabytes. Both
    /// stores let go under memory pressure (`NSCache`), and hold a few megabytes at most.
    static let blockLimit = 60_000

    // concurrency-allow: NSCache is documented thread-safe; layouts are made off the main thread.
    nonisolated(unsafe) private static let texts: NSCache<TextKey, NSAttributedString> = {
        let cache = NSCache<TextKey, NSAttributedString>()
        cache.countLimit = 4000
        cache.totalCostLimit = 600_000
        return cache
    }()
    // concurrency-allow: NSCache is documented thread-safe; layouts are made off the main thread.
    nonisolated(unsafe) private static let blocks: NSCache<BlockKey, BlockBox> = {
        let cache = NSCache<BlockKey, BlockBox>()
        cache.countLimit = 600
        cache.totalCostLimit = 400_000
        return cache
    }()
    // concurrency-allow: the address is the key of an associated object, never read or written.
    nonisolated(unsafe) private static let sizesKey = UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1)
    private static let warmed = Warmed()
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

    // MARK: Blocks

    /// The layout `make` builds for a markdown block, built once for the same block, state and
    /// environment (nil is kept too: the block stays SwiftUI).
    static func block(_ kind: MarkdownBlock.Kind, expanded: Bool, environment: ChatNativeEnvironment,
                      make: () -> ChatNativeLayout?) -> ChatNativeLayout? {
        let key = BlockKey(kind: kind, expanded: expanded, environment: environment)
        if let hit = warmed.layout(key) ?? blocks.object(forKey: key) { return hit.layout }
        let box = BlockBox(layout: make())
        let cost = cost(kind)
        if cost <= blockLimit { blocks.setObject(box, forKey: key, cost: cost + 64) }
        return box.layout
    }

    /// Lays `kinds` out (the blocks at the end of an answer that streams in, off the main thread)
    /// and keeps them, whatever their size, until the next call: the main thread, which lays the
    /// same blocks out for the row a moment later, finds them made.
    static func warm(_ kinds: [MarkdownBlock.Kind], environment: ChatNativeEnvironment) {
        var made: [BlockKey: BlockBox] = [:]
        for kind in kinds {
            let key = BlockKey(kind: kind, expanded: false, environment: environment)
            if let hit = warmed.layout(key) ?? blocks.object(forKey: key) {
                made[key] = hit
                continue
            }
            let layout = ChatNativeLayout.make(.block(messageID: "", block: MarkdownBlock(id: 0, kind: kind)), id: "", expanded: false,
                                               environment: environment)
            made[key] = warmed.layout(key) ?? blocks.object(forKey: key) ?? BlockBox(layout: layout)
        }
        warmed.set(made)
    }

    /// About how many characters a block's layout holds.
    private static func cost(_ kind: MarkdownBlock.Kind) -> Int {
        switch kind {
        case .heading(_, let text):
            return text.utf8.count
        case .paragraph(let text), .quote(let text), .math(let text):
            return text.utf8.count
        case .code(_, let code, _):
            return code.utf8.count
        case .list(let list):
            var total = 0
            for item in list.items { total += item.text.utf8.count + 8 }
            return total
        case .table(let table):
            var total = 0
            for cell in table.header { total += cell.utf8.count + 8 }
            for row in table.rows {
                for cell in row { total += cell.utf8.count + 8 }
            }
            return total
        case .rule:
            return 1
        }
    }

    // generic-class-allow: a key of a cache read from any thread; it never changes once made.
    private final class BlockKey: NSObject {
        let kind: MarkdownBlock.Kind
        let expanded: Bool
        let environment: ChatNativeEnvironment
        private let hashed: Int

        init(kind: MarkdownBlock.Kind, expanded: Bool, environment: ChatNativeEnvironment) {
            self.kind = kind
            self.expanded = expanded
            self.environment = environment
            var hasher = Hasher()
            hasher.combine(kind)
            hasher.combine(expanded)
            hasher.combine(environment)
            hashed = hasher.finalize()
        }

        override var hash: Int { hashed }

        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? BlockKey, hashed == other.hashed, expanded == other.expanded else { return false }
            return environment == other.environment && kind == other.kind
        }
    }

    // generic-class-allow: a made layout, shared between threads and never changed.
    private final class BlockBox: @unchecked Sendable {
        let layout: ChatNativeLayout?

        init(layout: ChatNativeLayout?) {
            self.layout = layout
        }
    }

    /// The blocks the last `warm` made.
    // generic-class-allow: read and written from any thread, each time under its lock.
    private final class Warmed: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [BlockKey: BlockBox] = [:]

        func layout(_ key: BlockKey) -> BlockBox? {
            lock.lock()
            defer { lock.unlock() }
            return made[key]
        }

        func set(_ made: [BlockKey: BlockBox]) {
            lock.lock()
            self.made = made
            lock.unlock()
        }
    }
}
#endif
