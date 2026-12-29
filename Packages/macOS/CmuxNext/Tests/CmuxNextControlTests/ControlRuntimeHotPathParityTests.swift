@testable import CmuxNextControl
import CmuxNextSettings
import Foundation
import Testing

struct ControlRuntimeHotPathParityTests {
    private struct SplitMix64 {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
        mutating func int(in range: Range<Int>) -> Int {
            range.lowerBound + Int(next() % UInt64(range.count))
        }
    }

    // MARK: - ControlSocketPath.sanitize & bundleTag

    private static let refSlugRegex = try? NSRegularExpression(pattern: "[^a-z0-9]+")

    private static func refSanitize(_ raw: String) -> String? {
        let lowered = raw.lowercased()
        let replaced = refSlugRegex?.stringByReplacingMatches(
            in: lowered,
            range: NSRange(lowered.startIndex..., in: lowered),
            withTemplate: "-"
        ) ?? lowered
        let slug = replaced.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return slug.isEmpty ? nil : slug
    }

    @Test("ControlSocketPath.sanitize matches reference NSRegularExpression across edge, Unicode, and fuzz inputs")
    func socketPathSanitizeParity() {
        let edgeInputs = [
            "", "-", "---", "   ", "a", "A", "0", "abc-123", "ABC_123",
            "--Foo__Bar  Baz!!--", "com.cmuxterm.app.debug.Wave35A",
            "İ", "İa", "aİb", "K", "ß", "café-bar", "🚀-tag-99",
            "hello\tworld\nnew", "___", "A1b2C3", "foo---bar",
        ]
        let path = ControlSocketPath.shared
        for input in edgeInputs {
            #expect(path.sanitize(input) == Self.refSanitize(input), "mismatch for \(input.debugDescription)")
        }

        let alphabet = Array("abcXYZ019-_./ :@!#éİK🚀")
        var rng = SplitMix64(state: 0x35A001)
        for _ in 0..<500 {
            let len = rng.int(in: 0..<36)
            var s = ""
            for _ in 0..<len {
                s.append(alphabet[rng.int(in: 0..<alphabet.count)])
            }
            #expect(path.sanitize(s) == Self.refSanitize(s), "fuzz mismatch for \(s.debugDescription)")
        }

        let bundleInputs: [String?] = [
            nil, "", "com.cmuxterm.app", "com.cmuxterm.app.debug",
            "com.cmuxterm.app.debug.My_Tag!", "  com.cmuxterm.app.nightly.PR-42  ",
            "com.cmuxterm.app.rc.---", "com.cmuxterm.app.staging.alpha.beta",
            "com.other.app.debug.tag",
        ]
        for bid in bundleInputs {
            let expected: String? = {
                let bundle = bid?.trimmingCharacters(in: .whitespaces) ?? ""
                for prefix in ["com.cmuxterm.app.debug", "com.cmuxterm.app.nightly", "com.cmuxterm.app.rc", "com.cmuxterm.app.staging"]
                where bundle.hasPrefix(prefix + ".") {
                    return Self.refSanitize(String(bundle.dropFirst(prefix.count + 1)))
                }
                return nil
            }()
            #expect(path.bundleTag(bid) == expected, "bundleTag mismatch for \(String(describing: bid))")
        }
    }

    // MARK: - normalizedControlTabID & ControlWindowInfo.publicID

    private static func refNormalizedTabID(_ raw: String) -> String {
        let hex = raw.replacingOccurrences(of: "-", with: "").lowercased()
        guard !raw.hasPrefix("tab_"), hex.count == 32, hex.allSatisfy(\.isHexDigit) else { return raw }
        return "tab_" + hex
    }

    private static func refWindowPublicID(_ key: String) -> String {
        guard let uuid = UUID(uuidString: key) else { return key }
        return ControlWindowInfo.publicPrefix + uuid.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
    }

    @Test("normalizedControlTabID and ControlWindowInfo.publicID match reference across edge and fuzz inputs")
    func idNormalizationParity() {
        let hexChars = Array("0123456789abcdefABCDEF-")
        let edgeInputs = [
            "", "tab_0123456789abcdef0123456789abcdef",
            "01234567-89ab-cdef-0123-456789abcdef",
            "01234567-89AB-CDEF-0123-456789ABCDEF",
            "0123456789abcdef0123456789abcdef",
            "--0123456789ABCDEF0123456789abcdef--",
            " 01234567-89ab-cdef-0123-456789abcdef",
            "01234567-89ab-cdef-0123-456789abcdeg",
            "{01234567-89ab-cdef-0123-456789abcdef}",
            "tab_01234567-89ab-cdef-0123-456789abcdef",
            String(repeating: "\u{FF21}", count: 32), // fullwidth A
            "01234567-89ab-cdef-0123-456789abcde",
            "01234567-89ab-cdef-0123-456789abcdef0",
        ]
        for input in edgeInputs {
            #expect(normalizedControlTabID(input) == Self.refNormalizedTabID(input), "tabID mismatch: \(input)")
            #expect(ControlWindowInfo.publicID(forKey: input) == Self.refWindowPublicID(input), "winID mismatch: \(input)")
        }

        var rng = SplitMix64(state: 0x35A002)
        for _ in 0..<400 {
            let uuid = UUID().uuidString
            let variant = rng.int(in: 0..<5)
            let sample: String
            switch variant {
            case 0: sample = uuid
            case 1: sample = uuid.lowercased()
            case 2: sample = "tab_" + uuid.lowercased().replacingOccurrences(of: "-", with: "")
            case 3: sample = "-" + uuid + "-"
            default:
                var s = ""
                let len = rng.int(in: 28..<40)
                for _ in 0..<len { s.append(hexChars[rng.int(in: 0..<hexChars.count)]) }
                sample = s
            }
            #expect(normalizedControlTabID(sample) == Self.refNormalizedTabID(sample))
            #expect(ControlWindowInfo.publicID(forKey: sample) == Self.refWindowPublicID(sample))
        }
    }

    // MARK: - ControlRouter+Validation & ControlCatalog

    private static func refFold(_ text: String) -> String {
        String(text.lowercased().filter { $0 != "-" && $0 != "_" })
    }

    @Test("ControlRouter validation, normalization, and ControlCatalog resolve parity")
    func validationAndCatalogParity() throws {
        let foldInputs = [
            "", "workspace", "workspace-group", "workspace_group", "WorkspaceGroup",
            "prompt-id", "prompt_id", "promptId", "PROMPT-ID", "--a__B--",
            "tab-group", "İ-test_Name", "café_BAR",
        ]
        for a in foldInputs {
            #expect(ControlRouter.foldedArgumentName(a) == Self.refFold(a))
            #expect(ControlRouter.normalizedKind(a) == Self.refFold(a))
            for b in foldInputs {
                #expect(ControlRouter.matchesNormalized(a, b) == (Self.refFold(a) == Self.refFold(b)))
            }
        }

        let action = ControlActionInfo(
            id: "cloud.startChat",
            title: "Start Chat",
            category: "cloud",
            categoryTitle: "Cloud",
            cliName: "cloud start-chat",
            symbol: "bubble",
            keywords: [],
            shortcut: nil,
            shortcutConfig: nil,
            arguments: [
                ControlArgumentInfo(name: "prompt-id", title: "Prompt", kind: .string, isRequired: true),
                ControlArgumentInfo(name: "space", title: "Space", kind: .string, isRequired: false),
                ControlArgumentInfo(
                    name: "mode",
                    title: "Mode",
                    kind: .enumeration,
                    isRequired: false,
                    choices: [
                        .init(value: "Fast", title: "Fast"),
                        .init(value: "Deep", title: "Deep"),
                    ]
                ),
            ],
            targets: ["workspace", "pane", "tab", "workspace-group"],
            requiresMask: 0,
            requires: [],
            isBound: true,
            isDebugOnly: false,
            mainMenu: nil
        )
        let roomAction = ControlActionInfo(
            id: "space.create",
            title: "Create Space",
            category: "space",
            categoryTitle: "Space",
            cliName: "space create",
            symbol: "plus",
            keywords: [],
            shortcut: nil,
            shortcutConfig: nil,
            arguments: [],
            targets: ["workspace"],
            requiresMask: 0,
            requires: [],
            isBound: true,
            isDebugOnly: false,
            mainMenu: nil
        )

        let catalog = ControlCatalog(
            actions: [action, roomAction],
            aliases: ["legacy.chat": "cloud.startChat"],
            targetKinds: ["workspace", "pane", "tab", "workspace-group"],
            debugActionsAvailable: true
        )
        #expect(catalog.resolve("cloud.startChat")?.id == "cloud.startChat")
        #expect(catalog.resolve("  cloud.startChat  ")?.id == "cloud.startChat")
        #expect(catalog.resolve("legacy.chat")?.id == "cloud.startChat")
        #expect(catalog.resolve("cloud   start-chat")?.id == "cloud.startChat")
        #expect(catalog.resolve("room create")?.id == "space.create")
        #expect(catalog.resolve("  room   create ")?.id == "space.create")
        #expect(catalog.resolveCLIName("cloud   start-chat")?.id == "cloud.startChat")
        #expect(catalog.resolveCLIName("cloud start-chat")?.id == "cloud.startChat")
        #expect(catalog.resolve("nonexistent") == nil)

        // Validated request with folded, renamed, and case-insensitive enum arguments
        let req1 = try ControlRouter.validatedRequest(
            for: action,
            params: [
                "target": .string("ws_abc123"),
                "args": .object([
                    "promptId": .string("p1"),
                    "room": .string("eng"),
                    "mode": .string("  DEEP "),
                ]),
            ],
            knownKinds: catalog.targetKinds,
            connection: ControlConnectionID(rawValue: 1)
        )
        #expect(req1.target == ControlTargetRef(kind: "workspace", id: "ws_abc123"))
        #expect(req1.arguments["prompt-id"] == .string("p1"))
        #expect(req1.arguments["space"] == .string("eng"))
        #expect(req1.arguments["mode"] == .string("Deep"))

        // Bare pane_ and tab_ public IDs resolve to matching allowed kind
        let req2 = try ControlRouter.validatedRequest(
            for: action,
            params: [
                "target": .string("tab_deadbeef"),
                "args": .object(["prompt-id": .string("p2")]),
            ],
            knownKinds: catalog.targetKinds,
            connection: ControlConnectionID(rawValue: 1)
        )
        #expect(req2.target == ControlTargetRef(kind: "tab", id: "tab_deadbeef"))

        // Normalized kind matching on workspace-group
        let req3 = try ControlRouter.validatedRequest(
            for: action,
            params: [
                "target": .string("Workspace_Group:g1"),
                "args": .object(["prompt-id": .string("p3")]),
            ],
            knownKinds: catalog.targetKinds,
            connection: ControlConnectionID(rawValue: 1)
        )
        #expect(req3.target == ControlTargetRef(kind: "workspace-group", id: "g1"))

        // Empty args fast path on roomAction
        let req4 = try ControlRouter.validatedRequest(
            for: roomAction,
            params: ["target": .string("workspace:w1")],
            knownKinds: catalog.targetKinds,
            connection: ControlConnectionID(rawValue: 1)
        )
        #expect(req4.target == ControlTargetRef(kind: "workspace", id: "w1"))
    }

    // MARK: - PublicIDTargetResolver

    @Test("PublicIDTargetResolver resolves exact, prefix, multi-session ambiguity, and publicID accurately")
    func publicIDTargetResolverParity() throws {
        let winUUID = "12345678-1234-1234-1234-123456789abc"
        let winPub = ControlWindowInfo.publicID(forKey: winUUID)
        var topology = ControlTopology()
        topology.isLoaded = true
        topology.windows = [
            ControlWindowInfo(id: winUUID, workspaceID: "ws_alpha", isKey: true, isVisible: true, focusedPaneID: "pane_1"),
        ]
        topology.workspaceGroups = [
            ControlWorkspaceGroupInfo(id: "grp_1", name: "Fleet", color: nil, isCollapsed: false),
        ]
        var tab1 = ControlTabInfo(id: "tab_1111", surface: "surf_1", kind: "terminal", title: "Shell", terminalID: "term_raw_1")
        tab1.terminalResourceID = "term_pub_1"
        let pane1 = ControlPaneInfo(
            id: "pane_1",
            handle: "p_handle_1",
            tabs: [tab1],
            tabGroups: [ControlTabGroupInfo(id: "tgrp_1", name: "Docs", color: nil, isCollapsed: false, memberIDs: ["tab_1111"])]
        )
        let screen1 = ControlScreenInfo(id: "screen_1", handle: "s_handle_1", panes: [pane1])
        topology.workspaces = [
            ControlWorkspaceInfo(id: "ws_alpha", handle: "w_h1", name: "Alpha", screens: [screen1], sessionID: "sess_a"),
            ControlWorkspaceInfo(id: "ws_shared", handle: "w_h2", name: "SharedA", screens: [], sessionID: "sess_a"),
            ControlWorkspaceInfo(id: "ws_shared", handle: "w_h3", name: "SharedB", screens: [], sessionID: "sess_b"),
        ]

        #expect(try PublicIDTargetResolver.resolve(ControlTargetRef(kind: "window", id: winPub), in: topology).id == winUUID)
        #expect(try PublicIDTargetResolver.resolve(ControlTargetRef(kind: "window", id: winUUID), in: topology).id == winUUID)
        #expect(try PublicIDTargetResolver.resolve(ControlTargetRef(kind: "window", id: "win_1234"), in: topology).id == winUUID)
        #expect(try PublicIDTargetResolver.resolve(ControlTargetRef(kind: "workspace", id: "ws_alpha"), in: topology).id == "ws_alpha")
        #expect(try PublicIDTargetResolver.resolve(ControlTargetRef(kind: "screen", id: "screen_1"), in: topology).id == "screen_1")
        #expect(try PublicIDTargetResolver.resolve(ControlTargetRef(kind: "pane", id: "pane_1"), in: topology).id == "pane_1")
        #expect(try PublicIDTargetResolver.resolve(ControlTargetRef(kind: "tab", id: "tab_1111"), in: topology).id == "tab_1111")
        #expect(try PublicIDTargetResolver.resolve(ControlTargetRef(kind: "terminal", id: "term_pub_1"), in: topology).id == "tab_1111")
        #expect(try PublicIDTargetResolver.resolve(ControlTargetRef(kind: "terminal", id: "term_raw_1"), in: topology).id == "tab_1111")
        #expect(try PublicIDTargetResolver.resolve(ControlTargetRef(kind: "tab-group", id: "tgrp_1"), in: topology).id == "tgrp_1")
        #expect(try PublicIDTargetResolver.resolve(ControlTargetRef(kind: "workspace-group", id: "Fleet"), in: topology).id == "grp_1")
        #expect(try PublicIDTargetResolver.resolve(ControlTargetRef(kind: "machine", id: "m1"), in: topology).id == "m1")

        #expect(PublicIDTargetResolver.publicID(of: ControlTargetRef(kind: "window", id: winUUID), in: topology) == winPub)
        #expect(PublicIDTargetResolver.publicID(of: ControlTargetRef(kind: "tab", id: "tab_1111"), in: topology) == "tab_1111")

        // Ambiguous workspace across two sessions
        var threwAmbiguous = false
        do {
            _ = try PublicIDTargetResolver.resolve(ControlTargetRef(kind: "workspace", id: "ws_shared"), in: topology)
        } catch let err as ControlError {
            threwAmbiguous = (err.code == "ambiguous")
        }
        #expect(threwAmbiguous)
    }

    // MARK: - BrowserPageCookie

    private static func refCookieIsSent(_ c: BrowserPageCookie, to url: URL, now: Date) -> Bool {
        guard let requestHost = url.host?.lowercased() else { return false }
        if let expires = c.expires, expires <= now.timeIntervalSince1970 { return false }
        if c.secure, url.scheme?.lowercased() != "https" { return false }
        let host = (c.domain.hasPrefix(".") ? String(c.domain.dropFirst()) : c.domain).lowercased()
        let hostOnly = !c.domain.hasPrefix(".")
        let domainMatch = requestHost == host || (!hostOnly && requestHost.hasSuffix("." + host))
        let encoded = url.path(percentEncoded: true)
        let requestPath = encoded.isEmpty ? "/" : encoded
        let pathMatch = requestPath == c.path || (requestPath.hasPrefix(c.path) && (c.path.hasSuffix("/") || requestPath.dropFirst(c.path.count).hasPrefix("/")))
        return domainMatch && pathMatch
    }

    private static func refCookieIsOnSite(_ c: BrowserPageCookie, _ site: String) -> Bool {
        let host = (c.domain.hasPrefix(".") ? String(c.domain.dropFirst()) : c.domain).lowercased()
        return !host.isEmpty && (host == site || site.hasSuffix("." + host) || host.hasSuffix("." + site))
    }

    private static func refCookieIsIn(_ c: BrowserPageCookie, domain other: String) -> Bool {
        let host = (c.domain.hasPrefix(".") ? String(c.domain.dropFirst()) : c.domain).lowercased()
        let o = other.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        return !o.isEmpty && (host == o || host.hasSuffix("." + o))
    }

    @Test("BrowserPageCookie matching methods match reference across domains, paths, schemes, and case")
    func cookieMatchingParity() {
        let domains = ["", ".", "example.com", ".example.com", ".EXAMPLE.COM", "api.example.com", ".sub.example.com", "notexample.com"]
        let paths = ["/", "/app", "/app/", "/app/v1", "/a"]
        let urls = [
            "https://example.com/",
            "http://example.com/",
            "HTTPS://API.EXAMPLE.COM/app/v1/items",
            "https://api.example.com/application",
            "https://sub.example.com/app",
            "https://notexample.com/app/",
            "https://deep.sub.example.com/a/b",
        ].compactMap(URL.init(string:))
        let sites = ["", "example.com", "EXAMPLE.COM", "api.example.com", "com", "notexample.com"]
        let clearDomains = ["", "...", "example.com", "..EXAMPLE.COM..", ".sub.example.com", "com"]
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        for domain in domains {
            for path in paths {
                for secure in [false, true] {
                    for exp in [nil, 1_699_999_999.0, 1_700_000_000.0, 1_700_000_001.0] {
                        let cookie = BrowserPageCookie(name: "sid", value: "v", domain: domain, path: path, expires: exp, secure: secure)
                        for url in urls {
                            #expect(cookie.isSent(to: url, now: now) == Self.refCookieIsSent(cookie, to: url, now: now))
                        }
                    }
                }
                let cookie = BrowserPageCookie(name: "sid", value: "v", domain: domain, path: path)
                for site in sites {
                    #expect(cookie.isOnSite(site) == Self.refCookieIsOnSite(cookie, site))
                }
                for other in clearDomains {
                    #expect(cookie.isIn(domain: other) == Self.refCookieIsIn(cookie, domain: other))
                }
            }
        }
    }

    // MARK: - ControlEventBus ring buffer & timestamp parity

    @Test("ControlEventBus ring buffer replay, wraparound, filtering, and ISO8601 timestamp parity")
    func eventBusParity() {
        let bus = ControlEventBus(retainLimit: 16, subscriberBuffer: 32)
        for i in 1...40 {
            let seq = bus.publish(
                name: i % 2 == 0 ? "even" : "odd",
                category: i % 3 == 0 ? "catA" : "catB",
                source: "test",
                payload: ["i": JSONValue(i)]
            )
            #expect(seq == Int64(i))
        }
        // Retained window is 25...40
        let subAll = bus.subscribe(after: 24, names: [], categories: [])
        #expect(subAll.replay.count == 16)
        #expect(subAll.replay.first?["seq"]?.intValue == 25)
        #expect(subAll.replay.last?["seq"]?.intValue == 40)
        #expect(subAll.ack["resume"]?["gap"]?.boolValue == false)
        subAll.cancel()

        let subGap = bus.subscribe(after: 10, names: ["even"], categories: ["catA"])
        #expect(subGap.ack["resume"]?["gap"]?.boolValue == true)
        let replaySeqs = subGap.replay.compactMap { $0["seq"]?.intValue }
        #expect(replaySeqs == [30, 36])
        subGap.cancel()

        let subPartial = bus.subscribe(after: 37, names: [], categories: [])
        #expect(subPartial.replay.compactMap { $0["seq"]?.intValue } == [38, 39, 40])
        subPartial.cancel()

        let subFuture = bus.subscribe(after: 100, names: [], categories: [])
        #expect(subFuture.replay.isEmpty)
        #expect(subFuture.ack["resume"]?["gap"]?.boolValue == true)
        subFuture.cancel()

        // Zero-retain limit edge case
        let zeroBus = ControlEventBus(retainLimit: 0, subscriberBuffer: 8)
        _ = zeroBus.publish(name: "a", category: "b", source: "s", payload: [:])
        let zeroSub = zeroBus.subscribe(after: 0, names: [], categories: [])
        #expect(zeroSub.replay.isEmpty)
        zeroSub.cancel()

        // Timestamp parity against Date.ISO8601FormatStyle across 1,000 timestamps
        let fixedDates: [Double] = [
            0.0, 0.001, 0.0079, 0.999, 0.9999,
            951_782_400.0, // 2000-02-29 leap day
            1_709_164_800.123, // 2024-02-29
            1_735_689_599.999, // 2024-12-31T23:59:59.999
            1_735_689_600.0,   // 2025-01-01T00:00:00.000
            -86_400.5,         // 1969-12-30T12:00:00.500
        ]
        for ts in fixedDates {
            let d = Date(timeIntervalSince1970: ts)
            let expected = d.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true))
            #expect(ControlEventBus.timestamp(for: d) == expected, "timestamp mismatch for \(ts)")
        }
        var rng = SplitMix64(state: 0x35A003)
        for _ in 0..<1_000 {
            let sec = Int64(rng.int(in: 0..<4_000_000_000))
            let ms = rng.int(in: 0..<1_000)
            let d = Date(timeIntervalSince1970: Double(sec) + Double(ms) / 1_000.0 + 0.0001)
            let expected = d.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true))
            #expect(ControlEventBus.timestamp(for: d) == expected)
        }
    }
}
