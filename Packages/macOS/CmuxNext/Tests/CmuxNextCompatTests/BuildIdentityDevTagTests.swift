import CmuxNextCompat
import Testing

/// Only a tagged DEV or staging build has a dev tag (its cloud build space); NIGHTLY, cmux NEXT's NIGHTLY, RC,
/// release and untagged builds have none and send no `X-Cmux-Build-Space`.
@Suite struct BuildIdentityDevTagTests {
    @Test("A tagged dev build's tag", arguments: [
        ("com.cmuxterm.app.debug.feat-x", nil, "feat-x"),
        ("com.cmuxterm.app.debug", "My_Tag 2", "my-tag-2"),
        ("com.cmuxterm.app.staging.rel-check", nil, "rel-check"),
    ] as [(String, String?, String)])
    func tagged(bundleID: String, bundledTag: String?, expected: String) {
        #expect(BuildIdentity(bundleID: bundleID, bundledTag: bundledTag).devTag == expected)
    }

    @Test("No dev tag for nightly, release, RC, an untagged DEV build or no bundle", arguments: [
        "com.cmuxterm.app.nightly", "com.cmuxterm.app.nightly.cmux-next", "com.cmuxterm.app", "com.cmuxterm.app.rc",
        "com.cmuxterm.app.rc.cmux-next", "com.cmuxterm.app.debug", "",
    ])
    func untagged(bundleID: String) {
        #expect(BuildIdentity(bundleID: bundleID, bundledTag: nil).devTag == nil)
    }

    @Test("Every DEV build and a tagged staging build must have a build space of their own", arguments: [
        "com.cmuxterm.app.debug", "com.cmuxterm.app.debug.feat-x", "com.cmuxterm.app.debug.___", "com.cmuxterm.app.staging.rel-check",
    ])
    func needsBuildSpace(bundleID: String) {
        #expect(BuildIdentity(bundleID: bundleID, bundledTag: nil).needsBuildSpace)
    }

    @Test("Nightly, cmux NEXT, RC, release, untagged staging, other bundles and no bundle need none", arguments: [
        "com.cmuxterm.app.nightly", "com.cmuxterm.app.nightly.cmux-next", "com.cmuxterm.app", "com.cmuxterm.app.rc",
        "com.cmuxterm.app.rc.cmux-next", "com.cmuxterm.app.staging", "com.cmuxterm.app.debugger", "com.apple.dt.xctest.tool", "",
    ])
    func needsNoBuildSpace(bundleID: String) {
        #expect(!BuildIdentity(bundleID: bundleID, bundledTag: nil).needsBuildSpace)
    }
}

import Foundation

@Suite struct BuildIdentityAndFailureRuntimeParityTests {
    @Test func componentTagSlugAndHashMatchReference() {
        func refComponent(_ raw: String) -> String? {
            var out = ""
            for scalar in raw.unicodeScalars {
                if scalar.isASCII, scalar.properties.isAlphabetic || ("0"..."9").contains(scalar) || scalar == "." || scalar == "_" {
                    out.unicodeScalars.append(scalar)
                } else if !out.hasSuffix("-") { out.append("-") }
            }
            let trimmed = out.trimmingCharacters(in: CharacterSet(charactersIn: "-."))
            return trimmed.isEmpty ? nil : trimmed
        }
        func refTagSlug(_ raw: String) -> String? {
            var slug = ""
            for scalar in raw.lowercased().unicodeScalars {
                if ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar) { slug.unicodeScalars.append(scalar) }
                else if !slug.hasSuffix("-") { slug.append("-") }
            }
            let trimmed = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            return trimmed.isEmpty ? nil : trimmed
        }
        let samples = [
            "", "...", "---", "com.cmuxterm.app.debug", "My_Tag 2", "  a/b:c@d  ",
            "..foo--bar..", "café_123", "İSTANBUL", "___", "A.B_C-D!E", "🚀hello🚀",
        ]
        for s in samples {
            #expect(BuildIdentity.component(of: s) == refComponent(s), "component mismatch for \(s)")
            #expect(BuildIdentity.tagSlug(of: s) == refTagSlug(s), "tagSlug mismatch for \(s)")
        }
        for bid in ["com.cmuxterm.app", "com.cmuxterm.app.nightly", "com.cmuxterm.app.debug.feat-x", "com.cmuxterm.app.bad/id", "  com.cmuxterm.app.rc.next  ", ""] {
            let id = BuildIdentity(bundleID: bid, bundledTag: "My Tag")
            var hash: UInt32 = 0x811c_9dc5
            for b in id.key.utf8 { hash ^= UInt32(b); hash = hash &* 0x0100_0193 }
            #expect(id.keyHash == String(format: "%08x", hash))
            #expect(BuildIdentity.isClassicSessionBundleID(bid) == (
                ["com.cmuxterm.app.nightly", "com.cmuxterm.app.staging", "com.cmuxterm.app.debug", "com.cmuxterm.app.rc"]
                    .contains { bid == $0 || bid.hasPrefix("\($0).") } || bid == "com.cmuxterm.app"
            ))
        }
    }

    @Test func browserEngineFailureSiteHostDedupeKeyAndReasonParity() throws {
        let urls = [
            "https://EXAMPLE.COM/a?b=1#c", "HTTPS://User@Sub.Example.COM:8443/path",
            "about:blank", "file:///Users/test/a.html", "cmux://settings/general",
        ]
        for raw in urls {
            let u = try #require(URL(string: raw))
            let refScheme = u.scheme?.lowercased()
            let refHost = u.host(percentEncoded: false)?.lowercased()
            let expected: String? = refScheme.flatMap { s in
                guard !s.isEmpty else { return nil }
                guard let h = refHost, !h.isEmpty else { return "\(s):" }
                return "\(s)://\(h)"
            }
            #expect(BrowserEngineFailure.site(of: u) == expected, "site mismatch for \(raw)")
        }
        #expect(BrowserEngineFailure.site(of: nil) == nil)
        let f1 = BrowserEngineFailure(kind: .helperEnded, code: -105, codeName: "ERR_NAME_NOT_RESOLVED",
                                      termination: "crashed", site: "https://example.com",
                                      processKind: "gpu-process", reason: "  " + String(repeating: "x", count: 150) + "  ")
        #expect(f1.host == "example.com")
        #expect(f1.dedupeKey == "helper_ended|crashed|-105|example.com|gpu-process")
        #expect(f1.reason == String(repeating: "x", count: 120))
        let f2 = BrowserEngineFailure(kind: .loadFailed, code: -2, site: "about:", reason: "  \t\n ")
        #expect(f2.host == nil)
        #expect(f2.dedupeKey == "load_failed|-|-2|-")
        #expect(f2.reason == nil)
    }
}
