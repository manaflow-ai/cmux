public import Foundation

/// Reads a Chromium profile's `Cookies` database through a private copy
/// (the browser may be running) and decrypts each value in memory.
public struct ChromiumCookieReader {
    /// Creates a reader for this browser format.
    public init() {}

    /// `crypto` is nil when the caller has no key yet; then only rows with a
    /// plaintext `value` (very old databases) are returned.
    public func read(_ database: URL, crypto: ChromiumCookieCrypto?, now: Date = Date()) throws -> CookieReadResult {
        let db = try SQLiteSnapshot(copying: database)
        let version = metaVersion(db)
        let columns = columnNames(db, table: "cookies")
        guard columns.contains("host_key"), columns.contains("encrypted_value") else {
            throw CookieImportError.malformed("cookies table")
        }
        let secure = columns.contains("is_secure") ? "is_secure" : "secure"
        let httpOnly = columns.contains("is_httponly") ? "is_httponly" : "httponly"
        let sameSite = columns.contains("samesite") ? "samesite" : "-1"
        let partition = columns.contains("top_frame_site_key") ? "top_frame_site_key" : "''"
        let hasCrossSiteColumn = columns.contains("has_cross_site_ancestor")
        let crossSite = hasCrossSiteColumn ? "has_cross_site_ancestor" : "-1"
        let hasExpires = columns.contains("has_expires") ? "has_expires" : "1"
        let sql = """
            SELECT host_key, name, value, encrypted_value, path, expires_utc, \(secure), \(httpOnly), \(sameSite), \
            \(partition), \(hasExpires), creation_utc, last_access_utc, \(crossSite) FROM cookies
            """
        var result = CookieReadResult(cookies: [])
        let session = crypto?.makeDecryptSession()
        let browserTime = BrowserTime()
        try db.query(sql) { row in
            let host = row.string(0) ?? ""
            let partitionSite: String?
            if let rawBytes = row.data(9), !rawBytes.isEmpty {
                // Fail closed on embedded NUL or invalid UTF-8 so a malformed partitioned
                // row can never truncate to "" and be imported as unpartitioned (CMUX-2536).
                guard !rawBytes.contains(0), let decoded = String(data: rawBytes, encoding: .utf8), !decoded.isEmpty else {
                    return true
                }
                partitionSite = decoded
            } else {
                partitionSite = nil
            }
            let encrypted = row.data(3) ?? Data()
            let value: String
            if encrypted.isEmpty {
                value = row.string(2) ?? ""
            } else if let session, let plain = try? session.decrypt(encrypted, hostKey: host, databaseVersion: version) {
                value = plain
            } else {
                result.undecryptable += 1
                return true
            }
            let expires = row.int64(10) != 0 ? browserTime.chromium(row.int64(5)) : nil
            let isSecure = row.int64(6) != 0
            let crossSiteAncestor: Bool
            if let partitionSite {
                let rawCrossSite = row.int64(13)
                if hasCrossSiteColumn && !row.isNull(13) && (rawCrossSite == 0 || rawCrossSite == 1) {
                    crossSiteAncestor = rawCrossSite != 0
                } else {
                    crossSiteAncestor = !Self.isSchemefulSameSite(host: host, isSecure: isSecure, partitionSite: partitionSite)
                }
            } else {
                crossSiteAncestor = false
            }
            let cookie = ImportedCookie(
                name: row.string(1) ?? "", value: value, domain: host, path: row.string(4) ?? "/",
                secure: isSecure, httpOnly: row.int64(7) != 0, sameSite: self.sameSite(row.int64(8)),
                expires: expires, created: browserTime.chromium(row.int64(11)), lastAccess: browserTime.chromium(row.int64(12)),
                partitionTopLevelSite: partitionSite, hasCrossSiteAncestor: crossSiteAncestor
            )
            if cookie.isExpired(at: now) {
                result.expired += 1
            } else {
                if partitionSite != nil { result.partitioned += 1 }
                result.cookies.append(cookie)
            }
            return true
        }
        // A key that decrypts none of many rows is the wrong key or format.
        if result.cookies.isEmpty, result.undecryptable > 0 { throw CookieImportError.undecryptable }
        return result
    }

    /// Pre-v22 Chromium DB without `has_cross_site_ancestor` (or NULL):
    /// conservative schemeful same-site fallback (both scheme and host must match).
    static func isSchemefulSameSite(host: String, isSecure: Bool, partitionSite: String) -> Bool {
        let fast: Bool? = partitionSite.utf8.withContiguousStorageIfAvailable { siteBuf in
            host.utf8.withContiguousStorageIfAvailable { hostBuf in
                schemefulSameSiteASCII(hostBuf: hostBuf, isSecure: isSecure, siteBuf: siteBuf)
            } ?? nil
        } ?? nil
        if let fast { return fast }
        let cleanHost = host.hasPrefix(".") ? String(host.dropFirst()).lowercased() : host.lowercased()
        let topURL = URL(string: partitionSite)
        let topScheme = topURL?.scheme?.lowercased() ?? ""
        let topHost = topURL?.host?.lowercased() ?? ""
        let cookieScheme = isSecure ? "https" : "http"
        return !topHost.isEmpty && topScheme == cookieScheme
            && (cleanHost == topHost || cleanHost.hasSuffix("." + topHost))
    }

    private static func schemefulSameSiteASCII(hostBuf: UnsafeBufferPointer<UInt8>, isSecure: Bool,
                                               siteBuf: UnsafeBufferPointer<UInt8>) -> Bool? {
        for i in 0..<siteBuf.count where siteBuf[i] >= 0x80 { return nil }
        for i in 0..<hostBuf.count where hostBuf[i] >= 0x80 { return nil }
        // Parse clean ASCII http:// or https:// scheme + host.
        guard siteBuf.count >= 8,
              (siteBuf[0] | 0x20) == 0x68, (siteBuf[1] | 0x20) == 0x74,
              (siteBuf[2] | 0x20) == 0x74, (siteBuf[3] | 0x20) == 0x70 else {
            return nil
        }
        let siteIsHTTPS: Bool
        let hostStart: Int
        if siteBuf[4] == 0x3A && siteBuf[5] == 0x2F && siteBuf[6] == 0x2F {
            siteIsHTTPS = false
            hostStart = 7
        } else if (siteBuf[4] | 0x20) == 0x73 && siteBuf[5] == 0x3A && siteBuf[6] == 0x2F && siteBuf[7] == 0x2F {
            siteIsHTTPS = true
            hostStart = 8
        } else {
            return nil
        }
        var cursor = hostStart
        while cursor < siteBuf.count {
            let b = siteBuf[cursor]
            if (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
                || (b >= 0x30 && b <= 0x39) || b == 0x2D || b == 0x2E {
                cursor += 1
            } else {
                break
            }
        }
        let topHostEnd = cursor
        guard topHostEnd > hostStart else { return nil }
        if cursor < siteBuf.count {
            let next = siteBuf[cursor]
            guard next == 0x3A || next == 0x2F || next == 0x3F || next == 0x23 else { return nil }
            if next == 0x3A {
                cursor += 1
                var hasDigit = false
                while cursor < siteBuf.count && siteBuf[cursor] >= 0x30 && siteBuf[cursor] <= 0x39 {
                    hasDigit = true
                    cursor += 1
                }
                guard hasDigit else { return nil }
            }
            if cursor < siteBuf.count {
                let tail = siteBuf[cursor]
                guard tail == 0x2F || tail == 0x3F || tail == 0x23 else { return nil }
                for i in cursor..<siteBuf.count where siteBuf[i] <= 0x20 || siteBuf[i] == 0x7F { return nil }
            }
        }
        guard siteIsHTTPS == isSecure else { return false }

        let cleanStart = (hostBuf.count > 0 && hostBuf[0] == 0x2E) ? 1 : 0
        let cleanLen = hostBuf.count - cleanStart
        let topLen = topHostEnd - hostStart
        guard cleanLen >= topLen else { return false }
        if cleanLen > topLen && hostBuf[cleanStart + cleanLen - topLen - 1] != 0x2E {
            return false
        }
        let cmpOffset = cleanStart + cleanLen - topLen
        for i in 0..<topLen {
            let a = hostBuf[cmpOffset + i]
            let b = siteBuf[hostStart + i]
            let la = (a >= 0x41 && a <= 0x5A) ? (a &+ 0x20) : a
            let lb = (b >= 0x41 && b <= 0x5A) ? (b &+ 0x20) : b
            if la != lb { return false }
        }
        return true
    }

    /// Chromium's `CookieSameSite`: -1 unspecified, 0 no restriction, 1 lax, 2 strict.
    func sameSite(_ raw: Int64) -> ImportedCookie.SameSite {
        switch raw {
        case 0: .none
        case 1: .lax
        case 2: .strict
        default: .unspecified
        }
    }

    func metaVersion(_ db: SQLiteSnapshot) -> Int {
        var version = 0
        try? db.query("SELECT value FROM meta WHERE key='version'") { row in
            version = Int(row.string(0) ?? "") ?? 0
            return false
        }
        return version
    }

    func columnNames(_ db: SQLiteSnapshot, table: String) -> Set<String> {
        var names: Set<String> = []
        try? db.query("PRAGMA table_info(\(table))") { row in
            if let name = row.string(1) { names.insert(name) }
            return true
        }
        return names
    }
}
