import Foundation

/// Constructable strict RFC 8259 UTF-8 JSON scanner for diff session manifests
/// (`.manifest-<token>.json`), branch session files (`.branch-session-*.json`),
/// and canonical realpath containment checks.
nonisolated struct DiffPatchManifestScanner: Sendable {
    struct Entry: Equatable, Sendable {
        let requestPath: String
        let filePath: String
        let mimeType: String
        let remote: Bool
    }

    init() {}

    /// Parses all valid manifest entries when `data` is a valid manifest JSON object whose
    /// `"token"` equals `expectedToken` and whose `"files"` array has at most `maximumFiles` objects.
    func parseManifestEntries(data: Data, expectedToken: String, maximumFiles: Int) -> [Entry]? {
        var tokenCopy = expectedToken
        return tokenCopy.withUTF8 { tokenBytes in
            data.withUnsafeBytes { raw in
                let bytes = raw.bindMemory(to: UInt8.self)
                var cursor = Cursor(bytes: bytes)
                let result = cursor.scanManifest(
                    expectedToken: tokenBytes, targetRequestPath: nil, maximumFiles: maximumFiles
                )
                return result.valid ? result.entries : nil
            }
        }
    }

    /// Finds the first valid manifest entry matching `requestPath` while strictly validating the
    /// full manifest JSON document, token, and `maximumFiles` limit without allocating strings for
    /// non-matching entries.
    func findManifestEntry(data: Data, expectedToken: String, requestPath: String, maximumFiles: Int) -> Entry? {
        var tokenCopy = expectedToken
        var reqCopy = requestPath
        return tokenCopy.withUTF8 { tokenBytes in
            reqCopy.withUTF8 { reqBytes in
                data.withUnsafeBytes { raw in
                    let bytes = raw.bindMemory(to: UInt8.self)
                    var cursor = Cursor(bytes: bytes)
                    let result = cursor.scanManifest(
                        expectedToken: tokenBytes, targetRequestPath: reqBytes, maximumFiles: maximumFiles
                    )
                    return result.valid ? result.matched : nil
                }
            }
        }
    }

    /// Extracts the top-level `"token"` string from a `.branch-session-*.json` payload.
    func parseBranchSessionToken(data: Data) -> String? {
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var cursor = Cursor(bytes: bytes)
            return cursor.scanBranchSessionToken()
        }
    }

    /// True when canonical `filePath` is strictly inside canonical `rootPath` on a path-component boundary.
    func isStrictlyContained(filePath: String, insideRoot rootPath: String) -> Bool {
        var fileCopy = filePath
        var rootCopy = rootPath
        return rootCopy.withUTF8 { rootBytes in
            fileCopy.withUTF8 { fileBytes in
                var rootEnd = rootBytes.count
                while rootEnd > 1 && rootBytes[rootEnd &- 1] == 0x2F { rootEnd &-= 1 }
                guard rootEnd > 0, fileBytes.count > rootEnd else { return false }
                if rootEnd == 1 && rootBytes[0] == 0x2F {
                    return fileBytes[0] == 0x2F && fileBytes.count > 1
                }
                for i in 0..<rootEnd where fileBytes[i] != rootBytes[i] { return false }
                return fileBytes[rootEnd] == 0x2F && fileBytes.count > rootEnd &+ 1
            }
        }
    }

    struct ManifestScanResult {
        var valid: Bool
        var entries: [Entry]
        var matched: Entry?
    }

    struct StringSlice {
        let start: Int
        let end: Int
        let hasEscape: Bool
    }

    struct Cursor {
        let bytes: UnsafeBufferPointer<UInt8>
        var pos: Int = 0
        static let maxDepth = 512

        var count: Int { bytes.count }

        mutating func skipWS() {
            while pos < count {
                let b = bytes[pos]
                if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { pos &+= 1 } else { break }
            }
        }

        mutating func scanBranchSessionToken() -> String? {
            skipWS()
            guard pos < count, bytes[pos] == 0x7B else { return nil }
            pos &+= 1
            skipWS()
            if pos < count && bytes[pos] == 0x7D { return nil }
            var token: String?
            var sawToken = false
            var closed = false
            while pos < count {
                guard let key = scanStringSlice() else { return nil }
                skipWS()
                guard pos < count, bytes[pos] == 0x3A else { return nil }
                pos &+= 1
                skipWS()
                if !sawToken && equalsASCII(key, "token") {
                    sawToken = true
                    if pos < count && bytes[pos] == 0x22 {
                        guard let val = scanStringSlice(), let decoded = decodeString(val) else { return nil }
                        token = decoded
                    } else {
                        guard skipValue(depth: 1) else { return nil }
                        token = nil
                    }
                } else {
                    guard skipValue(depth: 1) else { return nil }
                }
                skipWS()
                guard pos < count else { return nil }
                if bytes[pos] == 0x2C { pos &+= 1; skipWS(); continue }
                if bytes[pos] == 0x7D { pos &+= 1; closed = true; break }
                return nil
            }
            skipWS()
            guard closed, pos == count else { return nil }
            return token
        }

        mutating func scanManifest(
            expectedToken: UnsafeBufferPointer<UInt8>,
            targetRequestPath: UnsafeBufferPointer<UInt8>?,
            maximumFiles: Int
        ) -> ManifestScanResult {
            let empty = ManifestScanResult(valid: false, entries: [], matched: nil)
            skipWS()
            guard pos < count, bytes[pos] == 0x7B else { return empty }
            pos &+= 1
            skipWS()
            if pos < count && bytes[pos] == 0x7D { return empty }
            var tokenMatches = false
            var sawToken = false
            var sawFiles = false
            var hasValidFiles = false
            var entries: [Entry] = []
            var matched: Entry?
            var closed = false

            while pos < count {
                guard let key = scanStringSlice() else { return empty }
                skipWS()
                guard pos < count, bytes[pos] == 0x3A else { return empty }
                pos &+= 1
                skipWS()

                if !sawToken && equalsASCII(key, "token") {
                    sawToken = true
                    if pos < count && bytes[pos] == 0x22 {
                        guard let val = scanStringSlice() else { return empty }
                        tokenMatches = equalsUTF8(val, expectedToken)
                    } else {
                        guard skipValue(depth: 1) else { return empty }
                        tokenMatches = false
                    }
                } else if !sawFiles && equalsASCII(key, "files") {
                    sawFiles = true
                    if pos < count && bytes[pos] == 0x5B {
                        guard scanFilesArray(
                            targetRequestPath: targetRequestPath, maximumFiles: maximumFiles,
                            entries: &entries, matched: &matched, validArray: &hasValidFiles
                        ) else { return empty }
                    } else {
                        guard skipValue(depth: 1) else { return empty }
                    }
                } else {
                    guard skipValue(depth: 1) else { return empty }
                }

                skipWS()
                guard pos < count else { return empty }
                if bytes[pos] == 0x2C { pos &+= 1; skipWS(); continue }
                if bytes[pos] == 0x7D { pos &+= 1; closed = true; break }
                return empty
            }
            skipWS()
            guard closed, pos == count, tokenMatches, hasValidFiles else { return empty }
            return ManifestScanResult(valid: true, entries: entries, matched: matched)
        }

        private mutating func scanFilesArray(
            targetRequestPath: UnsafeBufferPointer<UInt8>?,
            maximumFiles: Int,
            entries: inout [Entry],
            matched: inout Entry?,
            validArray: inout Bool
        ) -> Bool {
            pos &+= 1
            skipWS()
            if pos < count && bytes[pos] == 0x5D {
                pos &+= 1
                validArray = true
                return true
            }
            var elementCount = 0
            var allObjects = true
            var closed = false
            while pos < count {
                elementCount &+= 1
                if pos < count && bytes[pos] == 0x7B {
                    let wantThis = targetRequestPath == nil || matched == nil
                    guard scanFileObject(
                        targetRequestPath: targetRequestPath, wantEntry: wantThis,
                        entries: &entries, matched: &matched
                    ) else { return false }
                } else {
                    allObjects = false
                    guard skipValue(depth: 2) else { return false }
                }
                skipWS()
                guard pos < count else { return false }
                if bytes[pos] == 0x2C { pos &+= 1; skipWS(); continue }
                if bytes[pos] == 0x5D { pos &+= 1; closed = true; break }
                return false
            }
            guard closed else { return false }
            validArray = allObjects && elementCount <= maximumFiles
            return true
        }

        private mutating func scanFileObject(
            targetRequestPath: UnsafeBufferPointer<UInt8>?,
            wantEntry: Bool,
            entries: inout [Entry],
            matched: inout Entry?
        ) -> Bool {
            pos &+= 1
            skipWS()
            if pos < count && bytes[pos] == 0x7D { pos &+= 1; return true }
            var reqSlice: StringSlice?
            var fileSlice: StringSlice?
            var mimeSlice: StringSlice?
            var isRemote = false
            var sawReq = false, sawFile = false, sawMime = false, sawRemote = false
            var closed = false

            while pos < count {
                guard let key = scanStringSlice() else { return false }
                skipWS()
                guard pos < count, bytes[pos] == 0x3A else { return false }
                pos &+= 1
                skipWS()

                if wantEntry && !sawReq && equalsASCII(key, "request_path") {
                    sawReq = true
                    if pos < count && bytes[pos] == 0x22 {
                        guard let val = scanStringSlice() else { return false }
                        reqSlice = val
                    } else {
                        guard skipValue(depth: 3) else { return false }
                    }
                } else if wantEntry && !sawFile && equalsASCII(key, "file_path") {
                    sawFile = true
                    if pos < count && bytes[pos] == 0x22 {
                        guard let val = scanStringSlice() else { return false }
                        fileSlice = val
                    } else {
                        guard skipValue(depth: 3) else { return false }
                    }
                } else if wantEntry && !sawMime && equalsASCII(key, "mime_type") {
                    sawMime = true
                    if pos < count && bytes[pos] == 0x22 {
                        guard let val = scanStringSlice() else { return false }
                        mimeSlice = val
                    } else {
                        guard skipValue(depth: 3) else { return false }
                    }
                } else if wantEntry && !sawRemote && equalsASCII(key, "remote_url") {
                    sawRemote = true
                    if pos &+ 3 < count && bytes[pos] == 0x6E && bytes[pos &+ 1] == 0x75
                        && bytes[pos &+ 2] == 0x6C && bytes[pos &+ 3] == 0x6C
                    {
                        pos &+= 4
                        isRemote = false
                    } else {
                        guard skipValue(depth: 3) else { return false }
                        isRemote = true
                    }
                } else {
                    guard skipValue(depth: 3) else { return false }
                }

                skipWS()
                guard pos < count else { return false }
                if bytes[pos] == 0x2C { pos &+= 1; skipWS(); continue }
                if bytes[pos] == 0x7D { pos &+= 1; closed = true; break }
                return false
            }
            guard closed else { return false }

            guard wantEntry, let req = reqSlice, let file = fileSlice, let mime = mimeSlice else { return true }
            if let target = targetRequestPath {
                guard equalsUTF8(req, target) else { return true }
                guard let r = decodeString(req), let f = decodeString(file), let m = decodeString(mime) else { return false }
                matched = Entry(requestPath: r, filePath: f, mimeType: m, remote: isRemote)
            } else {
                guard let r = decodeString(req), let f = decodeString(file), let m = decodeString(mime) else { return false }
                entries.append(Entry(requestPath: r, filePath: f, mimeType: m, remote: isRemote))
            }
            return true
        }
    }
}
