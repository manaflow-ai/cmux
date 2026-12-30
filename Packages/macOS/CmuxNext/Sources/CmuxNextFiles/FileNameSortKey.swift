import Foundation

/// A name's position in Finder's order, computed once so a sort compares bytes.
///
/// Finder orders names with `localizedStandardCompare`: case- and
/// accent-insensitive, digit runs by value ("file 2" before "file 10"),
/// punctuation before digits before letters. Calling it in a sort's
/// comparator costs ~400 ms for 100 000 names (PARITY.md, baseline). This key
/// gives the same primary order with one pass per name and word-wide byte
/// comparison:
///
/// - letters fold to lowercase without accents (ASCII without any Foundation call);
/// - ASCII punctuation maps below digits in the ICU root order (`_ - , ; : ! ? . ' " ( ) [ ] { } @ * / \ & # % ` ^ + < = > | ~ $`);
/// - each digit run becomes a marker, its length without leading zeros, then the digits.
///
/// Names whose keys tie (case or accent only) fall back to the raw name, so
/// the order is total and stable.
public struct FileNameSortKey: Sendable, Hashable, Comparable {
    /// The encoded key.
    public let bytes: [UInt8]

    /// The key of `name`.
    public init(_ name: String) {
        bytes = FileNameSortKeyEncoder().encode(name)
    }

    /// A key made of raw bytes (composite keys such as Kind order).
    init(bytes: [UInt8]) { self.bytes = bytes }

    public static func < (lhs: FileNameSortKey, rhs: FileNameSortKey) -> Bool {
        lhs.compare(rhs) < 0
    }

    /// Negative, zero or positive as `self` sorts before, with, or after `other`.
    public func compare(_ other: FileNameSortKey) -> Int {
        let encoder = FileNameSortKeyEncoder()
        return bytes.withUnsafeBufferPointer { a in
            other.bytes.withUnsafeBufferPointer { b in
                encoder.compare(a, b)
            }
        }
    }
}
