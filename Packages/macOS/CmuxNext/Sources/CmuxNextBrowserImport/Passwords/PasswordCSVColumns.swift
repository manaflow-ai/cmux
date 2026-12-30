import Foundation

/// The columns of a password CSV whose header names none that
/// ``PasswordCSVReader`` knows, as the person matched them in the column sheet
/// (indexes into the header row).
public struct PasswordCSVColumns: Equatable, Sendable {
    public var url: Int
    public var username: Int?
    public var password: Int

    public init(url: Int, username: Int?, password: Int) {
        self.url = url
        self.username = username
        self.password = password
    }
}

/// What the column sheet may show of a CSV it does not know: the header row's
/// names and how many rows follow, never a value. Nil when the first row may be
/// a sign-in rather than names: a field that looks like a website or an email
/// address, has no letter, or is long; or no data column holds a website
/// address at all (a file with no header row but a website column puts a
/// website in its first row). Such a row could hold a password, so cmux shows
/// none of it.
public struct PasswordCSVHeader: Equatable, Sendable {
    public let names: [String]
    public let rows: Int

    static let longestName = 40

    public static func read(_ bytes: UnsafeRawBufferPointer) -> PasswordCSVHeader? {
        var index = PasswordCSVReader.startIndex(in: bytes)
        var row: [PasswordCSVReader.Field] = []
        row.reserveCapacity(16)
        guard PasswordCSVReader.scanRow(in: bytes, index: &index, into: &row) else { return nil }
        let names = row.map { PasswordCSVReader.textTrimmedWhitespaces($0, in: bytes) }
        guard names.count >= 2, !names.contains(where: looksLikeData) else { return nil }

        // A website column in the data, whose header field is a name (checked above), not a website.
        // Checked on the bytes in place in a single streaming pass: a data field (maybe a password)
        // never becomes a String.
        var rowCount = 0
        var hasWebsiteColumn = false
        let columnCount = names.count
        while PasswordCSVReader.scanRow(in: bytes, index: &index, into: &row) {
            if row.count == 1 && row[0].isEmpty { continue }
            rowCount += 1
            if !hasWebsiteColumn {
                let limit = min(columnCount, row.count)
                for column in 0..<limit {
                    let field = UnsafeRawBufferPointer(rebasing: bytes[row[column].range])
                    if looksLikeWebsite(field) {
                        hasWebsiteColumn = true
                        break
                    }
                }
            }
        }
        guard hasWebsiteColumn else { return nil }
        return PasswordCSVHeader(names: names, rows: rowCount)
    }

    private static func looksLikeData(_ name: String) -> Bool {
        name.count > longestName || name.contains("@") || !name.contains(where: \.isLetter) || looksLikeWebsite(name)
    }

    /// "https://…", "www.…", or a dotted word with no space ("example.com").
    private static func looksLikeWebsite(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if let result = trimmed.utf8.withContiguousStorageIfAvailable({ buf in
            looksLikeWebsite(UnsafeRawBufferPointer(buf))
        }) {
            return result
        }
        return Array(trimmed.utf8).withUnsafeBytes(looksLikeWebsite)
    }

    private static func looksLikeWebsite(_ field: UnsafeRawBufferPointer) -> Bool {
        let dot = UInt8(ascii: "."), space = UInt8(ascii: " "), colon = UInt8(ascii: ":"), slash = UInt8(ascii: "/")
        var start = field.startIndex, end = field.endIndex
        while start < end, field[start] == space { start += 1 }
        while end > start, field[end - 1] == space { end -= 1 }
        let count = end - start
        var hasDot = false, hasSpace = false
        var index = start
        while index < end {
            let b = field[index]
            if b == dot {
                hasDot = true
            } else if b == space {
                hasSpace = true
            } else if b == colon && index + 2 < end && field[index + 1] == slash && field[index + 2] == slash {
                return true
            }
            index += 1
        }
        if count >= 4,
           (field[start] | 0x20) == 0x77,
           (field[start + 1] | 0x20) == 0x77,
           (field[start + 2] | 0x20) == 0x77,
           (field[start + 3] | 0x20) == 0x2E {
            return true
        }
        return hasDot && !hasSpace
    }
}
