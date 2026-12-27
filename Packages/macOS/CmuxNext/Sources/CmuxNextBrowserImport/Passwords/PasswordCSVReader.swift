import Foundation

/// Reads a password CSV the user exported from a browser or password manager
/// (Chrome, Edge, Safari, Firefox, 1Password, Bitwarden): a header row naming
/// the URL, username and password columns, then one sign-in per row (RFC 4180
/// quoting). Works on the bytes in place: each password goes from the file's
/// buffer straight into `SecretBytes` and is never a `String`; the caller
/// zeroes the buffer afterwards (plans/cmux-next/browser.md, "Browser import:
/// passwords and security").
public struct PasswordCSVReader: Sendable {
    public enum Failure: Error, Equatable, Sendable {
        /// No header names a URL and a password column.
        case noPasswordColumns
    }

    static let urlColumns: Set<String> = ["url", "login_uri", "website", "web site", "login url"]
    /// In order of preference: a row whose username is empty uses the next
    /// one it has (Proton Pass exports both email and username).
    static let usernameColumns = ["username", "login_username", "user name", "user", "login", "email"]
    static let passwordColumns: Set<String> = ["password", "login_password"]

    public init() {}

    /// `columns`: the person's match for a header with no known names (the column sheet); nil
    /// reads the header's names.
    public func read(_ bytes: UnsafeRawBufferPointer,
                     columns: PasswordCSVColumns? = nil) throws(Failure) -> (logins: [ImportedLogin], skipped: LoginSkipCounts) {
        var index = Self.startIndex(in: bytes)
        var row: [Field] = []
        row.reserveCapacity(16)
        guard Self.scanRow(in: bytes, index: &index, into: &row) else { throw .noPasswordColumns }
        let header = row.map { Self.textTrimmedWhitespaces($0, in: bytes).lowercased() }
        let urlColumn: Int, passwordColumn: Int, usernameColumns: [Int]
        if let columns {
            guard columns.url != columns.password, header.indices.contains(columns.url), header.indices.contains(columns.password)
            else { throw .noPasswordColumns }
            urlColumn = columns.url
            passwordColumn = columns.password
            usernameColumns = columns.username.flatMap { $0 == passwordColumn || !header.indices.contains($0) ? nil : [$0] } ?? []
        } else {
            guard let url = header.firstIndex(where: Self.urlColumns.contains),
                  let password = header.firstIndex(where: Self.passwordColumns.contains) else { throw .noPasswordColumns }
            urlColumn = url
            passwordColumn = password
            usernameColumns = Self.usernameColumns.compactMap(header.firstIndex(of:))
        }
        // Firefox lists HTTP authentication sign-ins with their realm; those are not web forms.
        let httpRealmColumn = header.firstIndex(of: "httprealm")

        var logins: [ImportedLogin] = []
        var skipped = LoginSkipCounts()
        var seen: Set<LoginDedupKey> = []
        let webFormParser = PasswordCSVWebFormParser()

        while Self.scanRow(in: bytes, index: &index, into: &row) {
            if row.count == 1 && row[0].isEmpty { continue }
            guard passwordColumn < row.count, !row[passwordColumn].isEmpty else {
                skipped.empty += 1
                continue
            }
            // Validate UTF-8 in place before allocating page-locked SecretBytes: doubled quotes
            // are ASCII (0x22) and never affect UTF-8 validity, so skipped rows avoid mlock/munlock.
            let passwordField = row[passwordColumn]
            guard UnsafeRawBufferPointer(rebasing: bytes[passwordField.range]).isValidUTF8 else {
                skipped.undecryptable += 1
                continue
            }
            let httpRealm = httpRealmColumn.map { $0 < row.count && !row[$0].isEmpty } ?? false
            let parsedWebForm: (url: String, realm: String)?
            if httpRealm || urlColumn >= row.count {
                parsedWebForm = nil
            } else {
                let urlField = row[urlColumn]
                parsedWebForm = webFormParser.parse(bytes, range: urlField.range, escaped: urlField.escaped)
            }
            guard let (url, realm) = parsedWebForm else {
                skipped.notWebForm += 1
                continue
            }
            var username = ""
            for col in usernameColumns where col < row.count {
                let field = row[col]
                if !Self.isBlankField(field, in: bytes) {
                    username = Self.text(field, in: bytes)
                    break
                }
            }
            // The first row for a site and username wins, as the export lists it.
            guard seen.insert(LoginDedupKey(realm: realm, username: username)).inserted else {
                skipped.duplicate += 1
                continue
            }
            let password = Self.secret(passwordField, in: bytes)
            logins.append(ImportedLogin(url: url, signonRealm: realm, username: username, password: password, created: nil))
        }
        return (logins, skipped)
    }

    /// The page URL (no user, password, query or fragment) and Chromium's
    /// match key ("https://example.com/", the host in ASCII, with a port only
    /// when it is not the scheme's own) for an http(s) sign-in.
    static func webForm(_ text: String) -> (url: String, realm: String)? {
        PasswordCSVWebFormParser().parse(text)
    }

    // MARK: Fields

    /// One field's bytes; `escaped` when it holds doubled quotes to undo.
    struct Field {
        var range: Range<Int>
        var escaped: Bool
        var isEmpty: Bool { range.isEmpty }
    }

    /// Starting byte offset, skipping a UTF-8 byte order mark when present.
    static func startIndex(in bytes: UnsafeRawBufferPointer) -> Int {
        bytes.count >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF ? 3 : 0
    }

    /// Scans the next CSV record into `fields`, reusing its backing storage.
    static func scanRow(in bytes: UnsafeRawBufferPointer, index: inout Int, into fields: inout [Field]) -> Bool {
        fields.removeAll(keepingCapacity: true)
        let count = bytes.count
        guard index < count else { return false }
        let quote = UInt8(ascii: "\""), comma = UInt8(ascii: ","), cr = UInt8(ascii: "\r"), lf = UInt8(ascii: "\n")
        while index < count {
            var field = Field(range: index..<index, escaped: false)
            if bytes[index] == quote {
                var end = index + 1
                while end < count {
                    if bytes[end] == quote {
                        if end + 1 < count, bytes[end + 1] == quote { field.escaped = true; end += 2; continue }
                        break
                    }
                    end += 1
                }
                field.range = (index + 1)..<min(end, count)
                index = end + 1
                while index < count, bytes[index] != comma, bytes[index] != cr, bytes[index] != lf { index += 1 }
            } else {
                var end = index
                while end < count, bytes[end] != comma, bytes[end] != cr, bytes[end] != lf { end += 1 }
                field.range = index..<end
                index = end
            }
            fields.append(field)
            if index < count, bytes[index] == comma {
                index += 1
                if index == count {
                    fields.append(Field(range: index..<index, escaped: false))
                    return true
                }
                continue
            }
            if index < count, bytes[index] == cr { index += 1 }
            if index < count, bytes[index] == lf { index += 1 }
            return true
        }
        return !fields.isEmpty
    }

    /// Every record's fields. A UTF-8 byte order mark is skipped; CRLF and LF both end a record.
    static func records(in bytes: UnsafeRawBufferPointer) -> [[Field]] {
        var records: [[Field]] = []
        var row: [Field] = []
        row.reserveCapacity(8)
        var index = startIndex(in: bytes)
        while scanRow(in: bytes, index: &index, into: &row) {
            records.append(row)
        }
        return records
    }

    /// A field that is not secret, as text.
    static func text(_ field: Field, in bytes: UnsafeRawBufferPointer) -> String {
        let slice = UnsafeRawBufferPointer(rebasing: bytes[field.range])
        guard field.escaped else { return String(decoding: slice, as: UTF8.self) }
        return unescapeDoubledQuotes(slice)
    }

    /// Trims `.whitespaces` directly on ASCII boundaries before decoding `String`.
    static func textTrimmedWhitespaces(_ field: Field, in bytes: UnsafeRawBufferPointer) -> String {
        guard !field.escaped else {
            return text(field, in: bytes).trimmingCharacters(in: .whitespaces)
        }
        if let trimmed = PasswordCSVWebFormParser.trimASCIIWhitespaces(bytes, range: field.range) {
            return String(decoding: UnsafeRawBufferPointer(rebasing: bytes[trimmed]), as: UTF8.self)
        }
        return String(decoding: UnsafeRawBufferPointer(rebasing: bytes[field.range]), as: UTF8.self)
            .trimmingCharacters(in: .whitespaces)
    }

    /// Checks whether `text(field, in: bytes).trimmingCharacters(in: .whitespaces).isEmpty` without allocating.
    static func isBlankField(_ field: Field, in bytes: UnsafeRawBufferPointer) -> Bool {
        if field.isEmpty { return true }
        if field.escaped { return false } // Contains at least one '"' after unescaping.
        var i = field.range.lowerBound
        let end = field.range.upperBound
        while i < end {
            let b = bytes[i]
            if b == 0x20 || b == 0x09 { i += 1; continue }
            if b < 0x80 { return false }
            return String(decoding: UnsafeRawBufferPointer(rebasing: bytes[field.range]), as: UTF8.self)
                .trimmingCharacters(in: .whitespaces).isEmpty
        }
        return true
    }

    /// Unescapes RFC 4180 doubled quotes (`""` -> `"`) in a single UTF-8 pass without Foundation bridging.
    private static func unescapeDoubledQuotes(_ slice: UnsafeRawBufferPointer) -> String {
        let count = slice.count
        let quote = UInt8(ascii: "\"")
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: count) { out in
            var written = 0
            var i = 0
            while i < count {
                let b = slice[i]
                out[written] = b
                written += 1
                if b == quote && i + 1 < count && slice[i + 1] == quote {
                    i += 2
                } else {
                    i += 1
                }
            }
            return String(decoding: UnsafeBufferPointer(start: out.baseAddress, count: written), as: UTF8.self)
        }
    }

    /// The password field, copied (doubled quotes undone) into its own locked buffer.
    static func secret(_ field: Field, in bytes: UnsafeRawBufferPointer) -> SecretBytes {
        SecretBytes(capacity: field.range.count) { out in
            var written = 0
            var index = field.range.lowerBound
            while index < field.range.upperBound {
                out[written] = bytes[index]
                written += 1
                index += field.escaped && bytes[index] == UInt8(ascii: "\"") ? 2 : 1
            }
            return written
        }
    }
}
