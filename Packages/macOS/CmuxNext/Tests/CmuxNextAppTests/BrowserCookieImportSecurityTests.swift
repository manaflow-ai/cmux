import CmuxNextBrowser
import CmuxNextBrowserImport
import CmuxNextCookieImport
import Foundation
import SQLite3
import Testing

@Suite struct BrowserCookieImportSecurityTests {
    @Test func importPreservesHostOnlyAndDomainCookieScope() throws {
        let hostOnly = ImportedCookie(
            name: "session", value: "test-value", domain: "accounts.example.com",
            secure: true, httpOnly: true
        )
        let hostOnlyWrite = try #require(ChromiumCookieDestination.write(for: hostOnly))
        #expect(hostOnlyWrite.url.host == "accounts.example.com")
        #expect(hostOnlyWrite.domain.isEmpty)
        #expect(hostOnlyWrite.partitionTopLevelSite == nil)

        let domain = ImportedCookie(
            name: "preference", value: "test-value", domain: ".example.com",
            secure: true
        )
        let domainWrite = try #require(ChromiumCookieDestination.write(for: domain))
        #expect(domainWrite.url.host == "example.com")
        #expect(domainWrite.domain == ".example.com")
    }

    @Test func importPreservesCHIPSPartitionKeyAndCrossSiteAncestor() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "cmux-chips-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appending(path: "Cookies")

        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let ddl = """
            CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT);
            INSERT INTO meta(key, value) VALUES ('version', '24');
            CREATE TABLE cookies(
                creation_utc INTEGER NOT NULL,
                host_key TEXT NOT NULL,
                top_frame_site_key TEXT NOT NULL,
                name TEXT NOT NULL,
                value TEXT NOT NULL,
                encrypted_value BLOB NOT NULL,
                path TEXT NOT NULL,
                expires_utc INTEGER NOT NULL,
                is_secure INTEGER NOT NULL,
                is_httponly INTEGER NOT NULL,
                last_access_utc INTEGER NOT NULL,
                has_expires INTEGER NOT NULL,
                samesite INTEGER NOT NULL,
                has_cross_site_ancestor INTEGER NOT NULL
            );
            INSERT INTO cookies VALUES (13380000000000000, 'embed.example.net', 'https://top.example.com', '__Host-part', 'secret-val', X'', '/', 0, 1, 1, 13380000000000000, 0, 0, 1);
            INSERT INTO cookies VALUES (13380000000000000, 'same.example.com', 'https://same.example.com', '__Host-same', 'same-val', X'', '/', 0, 1, 0, 13380000000000000, 0, 1, 0);
            INSERT INTO cookies VALUES (13380000000000000, 'plain.example.com', '', 'sid', 'plain-val', X'', '/', 0, 1, 1, 13380000000000000, 0, 1, 0);
            """
        #expect(sqlite3_exec(db, ddl, nil, nil, nil) == SQLITE_OK)

        let read = try ChromiumCookieReader().read(dbURL, crypto: nil)
        #expect(read.partitioned == 2)
        #expect(read.cookies.count == 3)

        let crossSite = try #require(read.cookies.first { $0.name == "__Host-part" })
        #expect(crossSite.partitionTopLevelSite == "https://top.example.com")
        #expect(crossSite.hasCrossSiteAncestor == true)

        let sameSite = try #require(read.cookies.first { $0.name == "__Host-same" })
        #expect(sameSite.partitionTopLevelSite == "https://same.example.com")
        #expect(sameSite.hasCrossSiteAncestor == false)

        let plain = try #require(read.cookies.first { $0.name == "sid" })
        #expect(plain.partitionTopLevelSite == nil)
        #expect(plain.hasCrossSiteAncestor == false)

        let writes = read.cookies.compactMap(ChromiumCookieDestination.write(for:))
        #expect(writes.count == 3)
        let json = try ChromiumCookieWrite.shimJSON(writes)
        let decoded = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]])
        let partRow = try #require(decoded.first { ($0["name"] as? String) == "__Host-part" })
        #expect(partRow["partition_top_level_site"] as? String == "https://top.example.com")
        #expect(partRow["has_cross_site_ancestor"] as? Bool == true)
        let sameRow = try #require(decoded.first { ($0["name"] as? String) == "__Host-same" })
        #expect(sameRow["partition_top_level_site"] as? String == "https://same.example.com")
        #expect(sameRow["has_cross_site_ancestor"] as? Bool == false)
        let plainRow = try #require(decoded.first { ($0["name"] as? String) == "sid" })
        #expect(plainRow["partition_top_level_site"] == nil)

        // CookieDomainFilter scopes CHIPS cookies by partition top-level site.
        let topFilter = CookieDomainFilter("top.example.com")
        #expect(topFilter.keeps(crossSite))
        #expect(!topFilter.keeps(sameSite))
        let embedOnlyFilter = CookieDomainFilter("embed.example.net")
        #expect(!embedOnlyFilter.keeps(crossSite))
    }

    @Test func preV22AndNullCrossSiteFallbackEnforcesSchemefulSameSite() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "cmux-chips-prev22-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appending(path: "Cookies")

        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let ddl = """
            CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT);
            INSERT INTO meta(key, value) VALUES ('version', '21');
            CREATE TABLE cookies(
                creation_utc INTEGER NOT NULL,
                host_key TEXT NOT NULL,
                top_frame_site_key TEXT NOT NULL,
                name TEXT NOT NULL,
                value TEXT NOT NULL,
                encrypted_value BLOB NOT NULL,
                path TEXT NOT NULL,
                expires_utc INTEGER NOT NULL,
                is_secure INTEGER NOT NULL,
                is_httponly INTEGER NOT NULL,
                last_access_utc INTEGER NOT NULL,
                has_expires INTEGER NOT NULL,
                samesite INTEGER NOT NULL
            );
            INSERT INTO cookies VALUES (13380000000000000, 'same.example.com', 'http://same.example.com', '__Host-cross-scheme', 'v1', X'', '/', 0, 1, 0, 13380000000000000, 0, 0);
            INSERT INTO cookies VALUES (13380000000000000, 'same.example.com', 'https://same.example.com', '__Host-same-scheme', 'v2', X'', '/', 0, 1, 0, 13380000000000000, 0, 0);
            INSERT INTO cookies VALUES (13380000000000000, 'expired.example.com', 'https://expired.example.com', '__Host-old', 'v3', X'', '/', 1, 1, 0, 13380000000000000, 1, 0);
            """
        #expect(sqlite3_exec(db, ddl, nil, nil, nil) == SQLITE_OK)

        let read = try ChromiumCookieReader().read(dbURL, crypto: nil)
        #expect(read.expired == 1)
        #expect(read.partitioned == 2)
        let crossScheme = try #require(read.cookies.first { $0.name == "__Host-cross-scheme" })
        #expect(crossScheme.hasCrossSiteAncestor == true)
        let sameScheme = try #require(read.cookies.first { $0.name == "__Host-same-scheme" })
        #expect(sameScheme.hasCrossSiteAncestor == false)
    }
}
