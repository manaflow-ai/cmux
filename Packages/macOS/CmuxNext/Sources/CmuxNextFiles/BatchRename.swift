public import Foundation

/// Finder's Rename Items sheet (select several items, Rename…): one rule
/// applied to each name's stem, so extensions stay.
///
/// ```swift
/// let rename = BatchRename(rule: .format(base: "Trip", style: .index, position: .afterName, start: 1))
/// rename.plan(["b.jpg", "a.jpg"], taken: folderNames) // "Trip 1.jpg", "Trip 2.jpg"
/// ```
public struct BatchRename: Sendable, Equatable {
    /// What changes in each name.
    public enum Rule: Sendable, Equatable {
        /// Replace Text: every `find` in the stem becomes `with`.
        case replace(find: String, with: String, caseSensitive: Bool)
        /// Add Text: `text` before or after the stem.
        case add(text: String, position: Position)
        /// Format: the stem becomes `base` plus a number or the date.
        case format(base: String, style: FormatStyle, position: Position, start: Int)
    }

    /// Where added text or the number goes.
    public enum Position: Sendable, Equatable {
        /// Before the name.
        case beforeName
        /// After the name (before the extension).
        case afterName
    }

    /// Finder's Format choices.
    public enum FormatStyle: Sendable, Equatable {
        /// Name and Index: "Trip 1".
        case index
        /// Name and Counter: "Trip 00001".
        case counter
        /// Name and Date: "Trip 2026-10-19 at 10.15.32".
        case date
    }

    /// Why one new name cannot be used.
    public enum Problem: Sendable, Equatable {
        /// Empty, `/`, `..` or too long.
        case invalid
        /// Another item in this rename gets the same name.
        case duplicate
        /// An item not in this rename has the name.
        case exists
    }

    /// One item's old and new name.
    public struct Item: Sendable, Equatable {
        /// The name now.
        public let from: String
        /// The name after the rename.
        public let to: String
        /// Why `to` cannot be used; nil when it can.
        public let problem: Problem?
        /// Whether the name changes at all.
        public var changes: Bool { from != to }
    }

    /// The rule.
    public var rule: Rule
    private let now: Date
    private let calendar: Calendar

    /// Makes a rename. `now` and `calendar` feed Name and Date (seams for tests).
    public init(rule: Rule, now: Date = Date(), calendar: Calendar = .current) {
        self.rule = rule
        self.now = now
        self.calendar = calendar
    }

    /// The new name of each of `names`, in order (the order sets Index and Counter).
    /// `taken` is every name in the folder; names in `names` count as free.
    public func plan(_ names: [String], taken: Set<String>) -> [Item] {
        guard !names.isEmpty else { return [] }
        let namer = FileNamer()
        let scanner = FilePathFastScanner()
        var leaving: Set<String>?
        var seen: Set<String> = []
        seen.reserveCapacity(names.count)
        var result: [Item] = []
        result.reserveCapacity(names.count)
        let cachedDateMark: String? = if case .format(_, .date, _, _) = rule { dateText() } else { nil }
        for (offset, name) in names.enumerated() {
            let to = newName(for: name, offset: offset, scanner: scanner, cachedDateMark: cachedDateMark)
            let problem: Problem?
            if !namer.isValid(to) {
                problem = .invalid
            } else if seen.contains(to) {
                problem = .duplicate
            } else if to != name, taken.contains(to) {
                let leavingSet: Set<String>
                if let existing = leaving {
                    leavingSet = existing
                } else {
                    let built = Set(names)
                    leaving = built
                    leavingSet = built
                }
                problem = leavingSet.contains(to) ? nil : .exists
            } else {
                problem = nil
            }
            seen.insert(to)
            result.append(Item(from: name, to: to, problem: problem))
        }
        return result
    }

    private func newName(for name: String, offset: Int, scanner: FilePathFastScanner, cachedDateMark: String?) -> String {
        let (stem, ext) = scanner.splitStemAndExtension(of: name)
        let suffix = ext.isEmpty ? "" : "." + ext
        switch rule {
        case .replace(let find, let with, let caseSensitive):
            guard !find.isEmpty else { return name }
            if caseSensitive {
                if !stem.contains(find) { return ext.isEmpty ? stem : (stem.utf8.contains(0x2F) ? stem + suffix : name) }
                return stem.replacingOccurrences(of: find, with: with) + suffix
            }
            if let replaced = Self.replaceASCIICaseInsensitive(in: stem, find: find, with: with, scanner: scanner) {
                if replaced == stem { return ext.isEmpty ? stem : (stem.utf8.contains(0x2F) ? stem + suffix : name) }
                return replaced + suffix
            }
            return stem.replacingOccurrences(of: find, with: with, options: [.caseInsensitive]) + suffix
        case .add(let text, let position):
            return (position == .beforeName ? text + stem : stem + text) + suffix
        case .format(let base, let style, let position, let start):
            let mark: String
            switch style {
            case .index: mark = String(start + offset)
            case .counter: mark = Self.formatCounter(start + offset)
            case .date: mark = cachedDateMark ?? dateText()
            }
            return (position == .beforeName ? "\(mark) \(base)" : "\(base) \(mark)") + suffix
        }
    }

    private static func formatCounter(_ value: Int) -> String {
        guard value >= 0 else { return String(format: "%05d", value) }
        if value >= 100_000 { return String(value) }
        return String(unsafeUninitializedCapacity: 5) { buf in
            var n = value
            for i in stride(from: 4, through: 0, by: -1) {
                buf[i] = UInt8(48 &+ (n % 10))
                n /= 10
            }
            return 5
        }
    }

    private static func replaceASCIICaseInsensitive(in stem: String, find: String, with replacement: String,
                                                    scanner: FilePathFastScanner) -> String? {
        guard scanner.isASCII(stem), scanner.isASCII(find) else { return nil }
        return stem.utf8.withContiguousStorageIfAvailable { hay -> String? in
            find.utf8.withContiguousStorageIfAvailable { pin -> String? in
                let n = pin.count
                let h = hay.count
                guard n <= h, let hayBase = hay.baseAddress, let pinBase = pin.baseAddress else { return stem }
                let firstB = pinBase[0]
                let firstLower = (firstB >= 0x41 && firstB <= 0x5A) ? (firstB | 0x20) : firstB
                let firstMask: UInt8 = (firstLower >= 0x61 && firstLower <= 0x7A) ? 0x20 : 0x00
                var out: [UInt8] = []
                var copiedUpTo = 0
                var i = 0
                let limit = h &- n
                while i <= limit {
                    if (hayBase[i] | firstMask) == firstLower {
                        var matched = true
                        var k = 1
                        while k < n {
                            let hb = hayBase[i &+ k]
                            let pb = pinBase[k]
                            let hl = (hb >= 0x41 && hb <= 0x5A) ? (hb | 0x20) : hb
                            let pl = (pb >= 0x41 && pb <= 0x5A) ? (pb | 0x20) : pb
                            if hl != pl {
                                matched = false
                                break
                            }
                            k &+= 1
                        }
                        if matched {
                            if out.isEmpty { out.reserveCapacity(h) }
                            if i > copiedUpTo {
                                out.append(contentsOf: UnsafeBufferPointer(rebasing: hay[copiedUpTo..<i]))
                            }
                            out.append(contentsOf: replacement.utf8)
                            i &+= n
                            copiedUpTo = i
                            continue
                        }
                    }
                    i &+= 1
                }
                if copiedUpTo == 0 { return stem }
                if copiedUpTo < h {
                    out.append(contentsOf: UnsafeBufferPointer(rebasing: hay[copiedUpTo..<h]))
                }
                return String(decoding: out, as: UTF8.self)
            } ?? nil
        } ?? nil
    }

    private func dateText() -> String {
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: now)
        let two = { (value: Int?) -> String in
            let v = value ?? 0
            guard v >= 0 && v < 100 else { return String(format: "%02d", v) }
            return String(unsafeUninitializedCapacity: 2) { buf in
                buf[0] = UInt8(48 &+ (v / 10))
                buf[1] = UInt8(48 &+ (v % 10))
                return 2
            }
        }
        return "\(parts.year ?? 0)-\(two(parts.month))-\(two(parts.day)) at \(two(parts.hour)).\(two(parts.minute)).\(two(parts.second))"
    }
}
