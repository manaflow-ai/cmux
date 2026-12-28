@testable import CmuxNextApp
import CmuxNextAgentPane
import CmuxNextBrowser
import CmuxNextCompat
import CmuxNextControl
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextFilesUI
import CmuxNextPages
import CmuxNextPalette
import CmuxNextSettings
@testable import CmuxNextTerminal
import CryptoKit
import Foundation
import Testing

@MainActor @Suite
struct AppRuntimeHotPathParityTests {
    // MARK: - Reference (BEFORE) implementations for exhaustive parity & Release -O benchmarks

    static func refIconPickerWire(_ value: CmuxNextSettings.JSONValue) -> CmuxNextDaemon.JSONValue? {
        guard JSONSerialization.isValidJSONObject(value.foundationObject),
              let data = try? JSONSerialization.data(withJSONObject: value.foundationObject) else { return nil }
        return try? JSONCoders.decode(CmuxNextDaemon.JSONValue.self, from: data)
    }

    static func refIconPickerPage(_ value: CmuxNextDaemon.JSONValue) -> CmuxNextSettings.JSONValue? {
        guard let data = try? JSONCoders.encode(value),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return nil }
        return CmuxNextSettings.JSONValue(foundation: object)
    }

    static func refIconPickerMerge(_ theirs: CmuxNextSettings.JSONValue, _ ours: CmuxNextSettings.JSONValue) -> CmuxNextSettings.JSONValue {
        var byKey: [String: (count: Double, last: Double)] = [:]
        let entries: [CmuxNextSettings.JSONValue] = (theirs["recents"]?.arrayValue ?? []) + (ours["recents"]?.arrayValue ?? [])
        for entry in entries {
            guard let key = entry["key"]?.stringValue, let count = entry["count"]?.doubleValue, let last = entry["last"]?.doubleValue
            else { continue }
            let old = byKey[key]
            byKey[key] = (max(old?.count ?? 0, count), max(old?.last ?? 0, last))
        }
        let sorted = byKey.sorted { $0.value.last > $1.value.last || ($0.value.last == $1.value.last && $0.key < $1.key) }
        let recents: [CmuxNextSettings.JSONValue] = sorted.prefix(36).map { key, value in
            .object(["key": .string(key), "count": .number(value.count), "last": .number(value.last)])
        }
        let tone: CmuxNextSettings.JSONValue = ours["tone"] ?? theirs["tone"] ?? .number(0)
        var merged: [String: CmuxNextSettings.JSONValue] = ["tone": tone, "recents": .array(recents)]
        if let mode = ours["symbolMode"] ?? theirs["symbolMode"] { merged["symbolMode"] = mode }
        return .object(merged)
    }

    static func refShortHost(_ name: String) -> String {
        if name.utf8.contains(UInt8(ascii: "/")) || name.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 || $0 == 58 }) { return name }
        return name.split(separator: ".").first.map(String.init) ?? name
    }

    static func refTabSearchEntries(_ topology: ControlTopology, _ facts: ControlTabSearchFacts) -> [TabSearchEntry] {
        var rank: [String: Int] = [:]
        var windowNumber: [String: Int] = [:]
        for (index, window) in topology.windows.enumerated() {
            for (position, workspace) in window.workspaceIDs.enumerated() where rank[workspace] == nil {
                rank[workspace] = index * 10_000 + position
                windowNumber[workspace] = index + 1
            }
        }
        let workspaces = topology.workspaces.enumerated().sorted { lhs, rhs in
            (rank[lhs.element.id] ?? Int.max / 2 + lhs.offset) < (rank[rhs.element.id] ?? Int.max / 2 + rhs.offset)
        }.map(\.element)
        let machineNames = Dictionary(topology.sessions.map { ($0.id, $0.machineName ?? $0.machineID) }, uniquingKeysWith: { first, _ in first })
        let current = topology.focus.tabID
        var entries: [TabSearchEntry] = []
        for workspace in workspaces {
            let machine = workspace.sessionID.flatMap { machineNames[$0] }
            let window = topology.windows.count > 1 ? windowNumber[workspace.id].map(TabSearchAppStrings.window) : nil
            for tab in workspace.panes.flatMap(\.tabs) where !facts.closing.contains(tab.id) {
                let kind: TabSearchEntry.Kind = switch tab.kind {
                case "terminal": .terminal
                case "browser": .browser
                case "remote-terminal": .remoteTerminal
                default: .other
                }
                entries.append(TabSearchEntry(
                    id: tab.id, kind: kind, title: facts.titles[tab.id] ?? tab.title, url: tab.url, cwd: tab.cwd, process: tab.agent,
                    workspaceID: workspace.id, workspaceTitle: workspace.name, windowTitle: window, machine: machine,
                    order: entries.count, state: .open(isCurrent: tab.id == current, lastActive: facts.lastActive[tab.id])))
            }
        }
        let closed = facts.closed.enumerated().map { index, record in
            TabSearchEntry(id: record.id, kind: record.kind == "browser" ? .browser : .terminal, title: record.title, url: record.url,
                           cwd: record.cwd, workspaceTitle: record.workspaceTitle, machine: record.machine, order: index,
                           state: .closed(closedAt: record.closedAt), isAvailable: record.isAvailable)
        }
        return entries + closed
    }

    static func refCmuxID(_ id: String) -> String {
        guard id != "bar" && id != "other" else { return id }
        return "bm_" + id.replacingOccurrences(of: "-", with: "").lowercased()
    }

    static func refMachineKey(_ machine: String) -> String {
        SHA256.hash(data: Data((BrowserTabOpen.machineKeyPrefix + machine).utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func refInstallOfToken(_ token: String) -> String? {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let install = claims["inst"] as? String, !install.isEmpty else { return nil }
        return install
    }

    static func refGhosttySlot(_ line: String) -> String {
        let parts = line.split(separator: "=", maxSplits: 2).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.first == "palette", parts.count > 1 else { return parts.first ?? line }
        return "palette \(parts[1])"
    }

    static func refGhosttyMerge(_ base: [String], _ edits: [String]) -> [String] {
        var lines = base
        for edit in edits {
            if let index = lines.firstIndex(where: { refGhosttySlot($0) == refGhosttySlot(edit) }) {
                lines[index] = edit
                lines.removeAll { $0 != edit && refGhosttySlot($0) == refGhosttySlot(edit) }
            } else {
                lines.append(edit)
            }
        }
        return lines
    }

    static func refTerminalDefaultColors(_ theme: GhosttyThemeColors) -> TerminalDefaultColors {
        func hex(_ color: GhosttyThemeColors.RGB) -> String { String(format: "#%02x%02x%02x", color.r, color.g, color.b) }
        return TerminalDefaultColors(foreground: hex(theme.foreground), background: hex(theme.background), cursor: theme.cursor.map(hex))
    }

    static func refCrashISO(_ date: Date) -> String {
        date.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true).timeZone(separator: .omitted))
    }

    static func refCrashStamp(_ date: Date) -> String {
        let components = Calendar(identifier: .gregorian).dateComponents(in: .current, from: date)
        return String(format: "%04d%02d%02d-%02d%02d%02d-%03d",
                      components.year ?? 0, components.month ?? 0, components.day ?? 0,
                      components.hour ?? 0, components.minute ?? 0, components.second ?? 0,
                      (components.nanosecond ?? 0) / 1_000_000)
    }

    static func refCrashSafe(_ text: String) -> String {
        String(text.map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" ? $0 : "_" })
    }

    static func refSameSite(_ a: URL, _ b: URL) -> Bool {
        a.scheme?.lowercased() == b.scheme?.lowercased()
            && a.host(percentEncoded: false)?.lowercased() == b.host(percentEncoded: false)?.lowercased()
            && a.port == b.port
    }

    static func refSamePage(_ a: URL, _ b: URL) -> Bool {
        refSameSite(a, b) && a.path(percentEncoded: true) == b.path(percentEncoded: true) && a.query == b.query
    }

    static func refResolveSites(
        for urls: [URL],
        tabs: [AgentReplySites.TabSnapshot],
        cachedIcon: (URL, String) -> Data?
    ) -> [URL: AgentPaneReplySite] {
        var out: [URL: AgentPaneReplySite] = [:]
        for url in urls {
            var site = AgentPaneReplySite()
            for tab in tabs where refSameSite(tab.url, url) {
                if site.title == nil, refSamePage(tab.url, url), !tab.title.isEmpty { site.title = tab.title }
                if site.iconPNG == nil, let icon = tab.icon {
                    site.iconPNG = cachedIcon(icon, tab.key)
                }
            }
            if site.iconPNG != nil || site.title != nil { out[url] = site }
        }
        return out
    }

    static func refBuildGitIndex(
        topPath: String,
        parsed: [String: FileGitState]
    ) -> (states: [String: FileGitState], folders: Set<String>) {
        var states: [String: FileGitState] = [:]
        var folders: Set<String> = []
        for (relative, state) in parsed {
            let path = (topPath as NSString).appendingPathComponent(relative)
            states[path] = state
            var parent = (path as NSString).deletingLastPathComponent
            while parent.count > topPath.count, folders.insert(parent).inserted {
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
        return (states, folders)
    }

    static func refFirstPartyEntries(roots: [String: URL], bundleResources: URL) -> [String: CEFPageSchemes.Entry] {
        func refInside(_ url: URL, _ folder: URL) -> Bool {
            let inner = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
            let outer = folder.standardizedFileURL.resolvingSymlinksInPath().pathComponents
            return inner.count > outer.count && Array(inner.prefix(outer.count)) == outer
        }
        func refRefusal(id: String, root: URL) -> Bool {
            guard PageID.isReserved(id) else { return true }
            guard FirstPartyPageSchemes.descriptors.contains(where: { $0.id == id.lowercased() }) else { return true }
            guard refInside(root, bundleResources) else { return true }
            return false
        }
        var out: [String: CEFPageSchemes.Entry] = [:]
        for (id, root) in roots.filter({ !refRefusal(id: $0.key, root: $0.value) }) {
            guard let page = FirstPartyPageSchemes.descriptors.first(where: { $0.id == id }) else { continue }
            out[id] = CEFPageSchemes.Entry(root: root, csp: page.csp.header, dynamicPrefixes: page.dynamicPrefixes.union(PageArtifactFrame.extraDynamicPrefixes(for: id)).sorted(), entry: page.entry)
        }
        return out
    }

    static func refImageMediaType(_ data: Data) -> String? {
        let bytes = [UInt8](data.prefix(12))
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return "image/png" }
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if bytes.count == 12, bytes.starts(with: Array("RIFF".utf8)), Array(bytes[8..<12]) == Array("WEBP".utf8) {
            return "image/webp"
        }
        return nil
    }

    // MARK: - Parity Tests

    @Test func iconPickerPrefsWirePageAndMergeParity() {
        let sampleRecents: [CmuxNextSettings.JSONValue] = (0..<60).map { i in
            let entry: [String: CmuxNextSettings.JSONValue] = [
                "key": .string("emoji:\(i)"),
                "count": .number(Double(i % 7)),
                "last": .number(Double(1_700_000_000 + (i * 13) % 41)),
            ]
            return .object(entry)
        }
        var theirsRecents = sampleRecents
        theirsRecents.append(.object(["key": .string("neg"), "count": .number(-5), "last": .number(-10)]))
        let nestedItems: [CmuxNextSettings.JSONValue] = [.null, .bool(true), .bool(false), .number(3.25), .string("hi café")]
        let theirs: CmuxNextSettings.JSONValue = .object([
            "tone": .number(2),
            "symbolMode": .string("hierarchical"),
            "recents": .array(theirsRecents),
            "nested": .array(nestedItems),
        ])
        let oursRecents: [CmuxNextSettings.JSONValue] = (20..<80).map { i in
            let entry: [String: CmuxNextSettings.JSONValue] = [
                "key": .string("emoji:\(i)"),
                "count": .number(Double((i * 3) % 11)),
                "last": .number(Double(1_700_000_000 + (i * 17) % 53)),
            ]
            return .object(entry)
        }
        let ours: CmuxNextSettings.JSONValue = .object([
            "tone": .number(4),
            "recents": .array(oursRecents),
        ])

        #expect(IconPickerPrefs.merge(theirs, ours) == Self.refIconPickerMerge(theirs, ours))
        #expect(IconPickerPrefs.merge(.null, .null) == Self.refIconPickerMerge(.null, .null))

        let wireCases: [CmuxNextSettings.JSONValue] = [
            theirs, ours, .array([.string("a"), .number(1)]), .null, .bool(true), .number(42), .string("scalar"),
            .object(["bad": .number(.nan)]), .object(["inf": .number(.infinity)]),
        ]
        for value in wireCases {
            #expect(IconPickerPrefsStore.wire(value) == Self.refIconPickerWire(value))
        }

        let pageCases: [CmuxNextDaemon.JSONValue] = [
            .null, .bool(false), .number(12.5), .string("hello"),
            .array([.object(["k": .string("v"), "n": .number(7)]), .null]),
            .object(["bad": .number(.nan)]),
        ]
        for value in pageCases {
            #expect(IconPickerPrefsStore.page(value) == Self.refIconPickerPage(value))
        }
    }

    @Test func controlSessionsShortHostParity() {
        let cases = [
            "", ".", "...", "localhost", "dev-backend",
            "dev-backend.us-central1-b.c.example.internal",
            ".leading.dot.host", "..multi..dot",
            "127.0.0.1", "10.0.0.42", "::1", "2001:db8::1",
            "host/session", "host.example.com/session", "a.b/c.d",
            "café.example.com", "a.\u{0301}b.c",
        ]
        for name in cases {
            #expect(ControlSessions.shortHost(name) == Self.refShortHost(name), "mismatch for \(name)")
        }
    }

    @Test func tabSearchEntriesParity() {
        let topology = Self.sampleTopology(windows: 4, workspacesPerWindow: 8, panesPerWorkspace: 2, tabsPerPane: 4)
        let facts = Self.sampleFacts(topology: topology)
        let actual = TabSearchEntries.entries(topology, facts)
        let expected = Self.refTabSearchEntries(topology, facts)
        #expect(actual == expected)
    }

    @Test func bookmarkChromiumSyncCmuxIDParity() {
        let cases = [
            "bar", "other", "", "01234567-89AB-CDEF-0123-456789ABCDEF",
            "a1b2c3d4-e5f6-7890-abcd-ef1234567890", "---", "UPPER-CASE-ID", "café-É-123",
        ]
        for id in cases {
            #expect(BookmarkChromiumSync.cmuxID(id) == Self.refCmuxID(id), "mismatch for \(id)")
        }
    }

    @Test func browserTabOpenMachineKeyAndSchemeParity() throws {
        let machines = ["", "vm-alpha01", "machine-12345678-abcd-ef00", "café-host-🚀", String(repeating: "x", count: 200)]
        for machine in machines {
            #expect(BrowserTabOpen.machineKey(machine: machine) == Self.refMachineKey(machine))
        }
        let validArgs: CmuxNextSettings.JSONValue = .object([
            "engine": .string("cef"),
            "url": .string("HTTP://127.0.0.1:8080/path"),
            "incarnation": .number(1),
            "generation": .number(2),
            "machineStore": .object([
                "machine": .string("vm-1"),
                "machineName": .string("vm"),
                "proxy": .object([
                    "kind": .string("http"),
                    "host": .string("127.0.0.1"),
                    "port": .number(8080),
                    "username": .string("user"),
                    "password": .string(String(repeating: "p", count: 32)),
                ]),
            ]),
        ])
        let req = try BrowserTabOpen.request(args: validArgs, page: BrowserTabOpen.callerPage)
        #expect(req.machine == "vm-1")
    }

    @Test func feedInstallPrincipalTokenParity() {
        func makeJWT(_ payloadJSON: String, header: String = #"{"alg":"EdDSA"}"#, sig: String = "sig123") -> String {
            func b64url(_ s: String) -> String {
                Data(s.utf8).base64EncodedString()
                    .replacingOccurrences(of: "+", with: "-")
                    .replacingOccurrences(of: "/", with: "_")
                    .replacingOccurrences(of: "=", with: "")
            }
            return "\(b64url(header)).\(b64url(payloadJSON)).\(sig)"
        }
        let tokens = [
            "", "a", "a.b", "a.b.c.d", "a..b", ".a.b.c",
            "hdr.!!!invalid!!!.sig",
            "hdr.a.sig", // rem == 1
            makeJWT(#"{"sub":"u1","inst":"inst_abc123","exp":1900000000}"#),
            makeJWT(#"{"inst":"inst-with-dashes_and_underscores","nested":{"a":[1,true,false,null,-2.5e+3]}}"#),
            makeJWT(#"{"inst":""}"#),
            makeJWT(#"{"inst":12345}"#),
            makeJWT(#"{"inst":null}"#),
            makeJWT(#"{"inst":"first","inst":"second"}"#),
            makeJWT(#"{"inst":"first","inst":99}"#),
            makeJWT(#"{"inst":"esc\u0041val"}"#),
            makeJWT(#"{"in\u0073t":"escaped_key"}"#),
            makeJWT(#"{"inst":"café"}"#),
            makeJWT(#"{"inst":"ok"} trailing"#),
            makeJWT(#"{"inst":"ok",}"#),
            makeJWT(#"["not","an","object"]"#),
            makeJWT(#"{}"#),
            // Already padded with =
            "eyJhbGciOiJFZERTQSJ9." + Data(#"{"inst":"padded_id"}"#.utf8).base64EncodedString() + ".sig",
        ]
        for token in tokens {
            #expect(FeedInstallPrincipal.install(ofToken: token) == Self.refInstallOfToken(token), "mismatch for \(token)")
        }
    }

    @Test func ghosttyThemeFilesParity() {
        let slotCases = [
            "", "====", "=foo", "background = #112233", "  foreground\t=\t#ffffff  ",
            "palette = 4 = #ff0000", "palette = 12=#00ff00", "palette=0=#000000",
            "palette = ", "palette=", "===palette===4=#fff", "   = 4", "palette = 4=5=6",
            "  café = #123456  ", "\u{00A0}background = #000000",
        ]
        for line in slotCases {
            #expect(GhosttyThemeFiles.slot(line) == Self.refGhosttySlot(line), "slot mismatch for \(line)")
        }

        let base = [
            "background = #101010",
            "foreground = #eeeeee",
            "palette = 0=#000000",
            "palette = 1=#ff0000",
            "palette = 1=#aa0000",
            "palette = 2=#00ff00",
            "palette = 2=#00ff00",
            "cursor-color = #ffffff",
        ]
        let edits = [
            "background = #202020",
            "palette = 1=#bb0000",
            "palette = 2=#00ff00",
            "palette = 15=#fafafa",
            "selection-background = #333333",
            "palette = 15=#fbfbfb",
        ]
        #expect(GhosttyThemeFiles.merge(base, edits) == Self.refGhosttyMerge(base, edits))
        #expect(GhosttyThemeFiles.merge(base, []) == Self.refGhosttyMerge(base, []))
        // Duplicate identical line in base with distinct then reverted edit:
        let trickyEdits = ["palette = 2=#00aa00", "palette = 2=#00ff00"]
        #expect(GhosttyThemeFiles.merge(base, trickyEdits) == Self.refGhosttyMerge(base, trickyEdits))

        let names = ["", " ", " Dracula", "Dracula ", "\tDracula", ".hidden", "a/b", "Dracula", "My Theme 2", String(repeating: "a", count: 256), "\u{00A0}Theme"]
        for name in names {
            let expected = !name.isEmpty && name.utf8.count <= 255 && name == name.trimmingCharacters(in: .whitespaces)
                && !name.hasPrefix(".") && !name.contains("/") && {
                    guard let spec = ThemeSpec(name) else { return false }
                    return spec.light == name && spec.dark == name
                }()
            #expect(GhosttyThemeFiles.isValidName(name) == expected, "isValidName mismatch for \(name)")
        }
    }

    @Test func terminalColorSyncParity() {
        let colors: [GhosttyThemeColors] = [
            GhosttyThemeColors(background: .init(r: 0, g: 0, b: 0), foreground: .init(r: 255, g: 255, b: 255), palette: [], selectionBackground: nil, selectionForeground: nil, cursor: .init(r: 0x0a, g: 0xbc, b: 0xde), backgroundOpacity: 1, backgroundBlur: 0),
            GhosttyThemeColors(background: .init(r: 0x1e, g: 0x1e, b: 0x2e), foreground: .init(r: 0xcd, g: 0xd6, b: 0xf4), palette: [], selectionBackground: nil, selectionForeground: nil, cursor: nil, backgroundOpacity: 1, backgroundBlur: 0),
        ]
        for theme in colors {
            #expect(TerminalDefaultColors(theme) == Self.refTerminalDefaultColors(theme))
        }
    }

    @Test func crashReportWriterParity() {
        let safeCases = ["", "com.cmuxterm.app-next", "chromium-renderer", "a/b:c d?e=f", "café-日本語_1.2", "___...---"]
        for text in safeCases {
            #expect(CrashReportWriter.safe(text) == Self.refCrashSafe(text), "safe mismatch for \(text)")
        }
        let timestamps: [Double] = [
            0.0, 0.123, 86_400.0, 1_700_000_000.0, 1_700_000_000.123, 1_700_000_000.001,
            1_709_164_800.5, // 2024-02-29T00:00:00.500Z (leap day)
            1_735_689_599.25, // 2024-12-31T23:59:59.250Z
            1_767_225_600.987, // 2026-01-01T00:00:00.987Z
            1_700_000_000.0004,
            1_700_000_000.0006,
            1_700_000_000.9994,
            1_700_000_000.9996,
            -86_400.5, // pre-1970 fallback
        ]
        for t in timestamps {
            let d = Date(timeIntervalSince1970: t)
            #expect(CrashReportWriter.iso(d) == Self.refCrashISO(d), "iso mismatch for \(t)")
            #expect(CrashReportWriter.stamp(d) == Self.refCrashStamp(d), "stamp mismatch for \(t)")
        }
    }

    @Test func firstPartyPageSchemesParity() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("fpps-\(UUID().uuidString)")
        let resources = tmp.appendingPathComponent("Resources")
        let inside = resources.appendingPathComponent("webviews/settings")
        let sibling = tmp.appendingPathComponent("Resources2/settings")
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        #expect(FirstPartyPageSchemes.refusal(id: "cmux.settings", root: inside, bundleResources: resources) == nil)
        #expect(FirstPartyPageSchemes.refusal(id: "CMUX.SETTINGS", root: inside, bundleResources: resources) == nil)
        #expect(FirstPartyPageSchemes.refusal(id: "cmux.unknown", root: inside, bundleResources: resources) == .notShipped("cmux.unknown"))
        #expect(FirstPartyPageSchemes.refusal(id: "cmux.settings", root: sibling, bundleResources: resources) == .outsideBundle("cmux.settings"))
        #expect(FirstPartyPageSchemes.refusal(id: "other.page", root: inside, bundleResources: resources) == .notReserved("other.page"))
        #expect(FirstPartyPageSchemes.isStrictlyInside(inside, resources) == true)
        #expect(FirstPartyPageSchemes.isStrictlyInside(sibling, resources) == false)
        #expect(FirstPartyPageSchemes.isStrictlyInside(resources, resources) == false)

        let roots: [String: URL] = [
            "cmux.settings": inside,
            "cmux.diff": inside,
            "cmux.unknown": inside,
            "cmux.files": sibling,
        ]
        let accepted = FirstPartyPageSchemes.accepted(roots: roots, bundleResources: resources)
        #expect(Set(accepted.keys) == ["cmux.settings", "cmux.diff"])
        let entries = FirstPartyPageSchemes.entries(roots: roots, bundleResources: resources)
        #expect(Set(entries.keys) == ["cmux.settings", "cmux.diff"])
    }

    @Test func agentReplySitesParity() throws {
        let u1 = try #require(URL(string: "https://GitHub.com:443/manaflow-ai/cmux/pull/1?tab=files"))
        let u2 = try #require(URL(string: "HTTPS://github.com:443/manaflow-ai/cmux/pull/1?tab=files"))
        let u3 = try #require(URL(string: "https://github.com:443/manaflow-ai/cmux/pull/2"))
        let u4 = try #require(URL(string: "https://github.com:8443/manaflow-ai/cmux/pull/1?tab=files"))
        let u5 = try #require(URL(string: "https://example.com/path"))
        let pairList = [u1, u2, u3, u4, u5]
        for a in pairList {
            for b in pairList {
                #expect(AgentReplySites.sameSite(a, b) == Self.refSameSite(a, b))
                #expect(AgentReplySites.samePage(a, b) == Self.refSamePage(a, b))
            }
        }

        let icon1 = try #require(URL(string: "https://github.com/favicon.ico"))
        let icon2 = try #require(URL(string: "https://example.com/favicon.ico"))
        let tabs: [AgentReplySites.TabSnapshot] = [
            .init(url: u3, icon: icon1, title: "PR 2", key: "t1"),
            .init(url: u2, icon: icon1, title: "PR 1", key: "t2"),
            .init(url: u5, icon: icon2, title: "", key: "t3"),
        ]
        let png1 = Data([1, 2, 3])
        let png2 = Data([4, 5, 6])
        let lookup: (URL, String) -> Data? = { icon, _ in icon == icon1 ? png1 : png2 }
        let urls = [u1, u3, u4, u5, u1]
        #expect(AgentReplySites.resolveSites(for: urls, tabs: tabs, cachedIcon: lookup) == Self.refResolveSites(for: urls, tabs: tabs, cachedIcon: lookup))
    }

    @Test func fileExplorerGitIndexParity() {
        let top = "/Users/dev/project"
        let parsed: [String: FileGitState] = [
            "README.md": .modified,
            "Sources/App/Main.swift": .modified,
            "Sources/App/Sub/Helper.swift": .added,
            "Sources/Core/Engine.swift": .untracked,
            "Tests/Unit/Spec.swift": .deleted,
            "trailing/slash/": .modified,
            "double//slash/file.swift": .renamed,
        ]
        let actual = FileExplorerModel.buildGitIndex(topPath: top, parsed: parsed)
        let expected = Self.refBuildGitIndex(topPath: top, parsed: parsed)
        #expect(actual.states == expected.states)
        #expect(actual.folders == expected.folders)
    }

    @Test func iconAssetMediaTypeParity() {
        let samples: [Data] = [
            Data(),
            Data([0x89, 0x50]),
            Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00]),
            Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00]),
            Data([0x52, 0x49, 0x46, 0x46, 0x10, 0x00, 0x00, 0x00, 0x57, 0x45, 0x42, 0x50, 0x56]),
            Data([0x52, 0x49, 0x46, 0x46, 0x10, 0x00, 0x00, 0x00, 0x41, 0x56, 0x49, 0x20]),
            Data("GIF89a......".utf8),
        ]
        for sample in samples {
            #expect(IconAssetKind.image.mediaType(of: sample) == Self.refImageMediaType(sample))
        }
    }

    // MARK: - Fixture helpers

    static func sampleTopology(windows: Int, workspacesPerWindow: Int, panesPerWorkspace: Int, tabsPerPane: Int) -> ControlTopology {
        var topology = ControlTopology()
        topology.sessions = [
            ControlSessionInfo(id: "sess-local", qualifier: "local", machineID: "local", machineName: "macbook", isHome: true),
            ControlSessionInfo(id: "sess-remote", qualifier: "dev", machineID: "vm-1", machineName: "dev-box", isHome: false, transport: "cloud"),
        ]
        var allWorkspaces: [ControlWorkspaceInfo] = []
        var allWindows: [ControlWindowInfo] = []
        var tabCounter = 0
        for w in 0..<windows {
            var wsIDs: [String] = []
            for ws in 0..<workspacesPerWindow {
                let wsID = "ws_\(w)_\(ws)"
                wsIDs.append(wsID)
                var panes: [ControlPaneInfo] = []
                for p in 0..<panesPerWorkspace {
                    var tabs: [ControlTabInfo] = []
                    for t in 0..<tabsPerPane {
                        tabCounter += 1
                        let tabID = "tab_\(tabCounter)"
                        let kind = (t % 2 == 0) ? "terminal" : "browser"
                        tabs.append(ControlTabInfo(
                            id: tabID, surface: "surf_\(tabCounter)", kind: kind, title: "Tab \(tabCounter)",
                            cwd: kind == "terminal" ? "/Users/dev/project" : nil,
                            url: kind == "browser" ? "https://example.com/\(tabCounter)" : nil))
                    }
                    panes.append(ControlPaneInfo(id: "pane_\(w)_\(ws)_\(p)", handle: "ph_\(p)", tabs: tabs))
                }
                let screen = ControlScreenInfo(id: "scr_\(w)_\(ws)", handle: "sh", panes: panes)
                allWorkspaces.append(ControlWorkspaceInfo(
                    id: wsID, handle: "wh_\(ws)", name: "Workspace \(w)-\(ws)",
                    screens: [screen], sessionID: (ws % 3 == 0) ? "sess-remote" : "sess-local"))
            }
            allWindows.append(ControlWindowInfo(id: "win_\(w)", workspaceID: wsIDs.first, workspaceIDs: wsIDs, isKey: w == 0, isVisible: true, focusedPaneID: nil))
        }
        // Reverse workspace order in topology so sorting does real work
        topology.windows = allWindows
        topology.workspaces = allWorkspaces.reversed()
        topology.focus = ControlFocus(tabID: "tab_5")
        return topology
    }

    static func sampleFacts(topology: ControlTopology) -> ControlTabSearchFacts {
        let now = Date(timeIntervalSince1970: 1_767_225_600)
        var lastActive: [String: Date] = [:]
        var titles: [String: String] = [:]
        for i in 1...40 {
            lastActive["tab_\(i)"] = now.addingTimeInterval(Double(-i * 30))
            if i % 4 == 0 { titles["tab_\(i)"] = "Custom Title \(i)" }
        }
        let closed = (0..<12).map { i in
            ControlClosedTab(id: "closed_\(i)", kind: i % 2 == 0 ? "browser" : "terminal", title: "Closed \(i)", closedAt: now.addingTimeInterval(Double(-i * 60)))
        }
        return ControlTabSearchFacts(lastActive: lastActive, closing: ["tab_3", "tab_17"], closed: closed, titles: titles)
    }
}
