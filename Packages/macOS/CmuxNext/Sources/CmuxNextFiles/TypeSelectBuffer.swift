public import Foundation

/// Finder's type-select: typed letters within a short pause build a prefix,
/// and the first item at or after that prefix in name order is selected.
public struct TypeSelectBuffer: Sendable {
    /// Typing pauses longer than this start a new prefix (Finder: about 1 s).
    public var timeout: TimeInterval
    private var text = ""
    private var last: Date?

    /// Makes an empty buffer.
    public init(timeout: TimeInterval = 1.0) { self.timeout = timeout }

    /// The prefix after typing `characters` at `now`.
    public mutating func type(_ characters: String, at now: Date) -> String {
        if let last, now.timeIntervalSince(last) > timeout { text = "" }
        last = now
        text += characters
        return text
    }

    /// The index in `entries` (in name order) that type-select picks for
    /// `prefix`: the first whose name starts with it, else the first that
    /// sorts after it (Finder lands on the nearest item), else the last.
    public func match(_ prefix: String, in entries: [FileEntry]) -> Int? {
        guard !entries.isEmpty, !prefix.isEmpty else { return nil }
        let scanner = FilePathFastScanner()
        let asciiPrefix: [UInt8]? = prefix.utf8.withContiguousStorageIfAvailable { bytes -> [UInt8]? in
            guard scanner.isASCII(bytes), let base = bytes.baseAddress else { return nil }
            return [UInt8](unsafeUninitializedCapacity: bytes.count) { dst, initializedCount in
                for i in 0..<bytes.count {
                    let b = base[i]
                    dst[i] = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                }
                initializedCount = bytes.count
            }
        } ?? nil
        let needle: String = if let asciiPrefix {
            String(decoding: asciiPrefix, as: UTF8.self)
        } else {
            prefix.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        }
        if let asciiPrefix {
            let found: Int? = asciiPrefix.withUnsafeBufferPointer { pin in
                for i in entries.indices {
                    let name = entries[i].name
                    if let matched = scanner.hasASCIIFoldedPrefix(name, lowercasedPrefix: pin) {
                        if matched { return i }
                    } else if name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).hasPrefix(needle) {
                        return i
                    }
                }
                return nil
            }
            if let found { return found }
        } else if let exact = entries.firstIndex(where: {
            $0.name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).hasPrefix(needle)
        }) {
            return exact
        }
        let key = FileNameSortKey(prefix)
        var bestIndex: Int?
        for i in entries.indices {
            let candidate = entries[i].sortKey
            if candidate.compare(key) > 0 {
                if let current = bestIndex {
                    if candidate.compare(entries[current].sortKey) < 0 { bestIndex = i }
                } else {
                    bestIndex = i
                }
            }
        }
        return bestIndex ?? entries.indices.last
    }
}
