import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation
import Testing

@Suite("Sidebar runtime hot-path parity")
struct SidebarRuntimeHotPathParityTests {
    // MARK: - Reference oracles (exact pre-optimization implementations)

    private static func refFilterMatches(_ query: String, in sections: [SidebarSection]) -> Set<WorkspaceID>? {
        let tokens = query.split(whereSeparator: \.isWhitespace).map { SidebarFilter.normalize(String($0)) }
        guard !tokens.isEmpty else { return nil }
        var result = Set<WorkspaceID>()
        for ws in sections.flatMap(\.workspaces) {
            let folderLine: String? = {
                let parts = [ws.directory, ws.branch].compactMap { $0?.isEmpty == false ? $0 : nil }
                return parts.isEmpty ? nil : parts.joined(separator: WorkspaceRowContent.separator)
            }()
            let haystack = SidebarFilter.normalize([ws.title, folderLine ?? "", ws.status ?? ""].joined(separator: " "))
            if tokens.allSatisfy({ haystack.contains($0) }) { result.insert(ws.id) }
        }
        return result
    }

    private static func refChiefTaskTitle(_ s: String) -> String? {
        var rest = s.drop(while: \.isWhitespace)
        if let dot = rest.range(of: " · "), rest.first == "a",
           rest.distance(from: rest.startIndex, to: dot.lowerBound) > 1,
           rest[rest.index(after: rest.startIndex)..<dot.lowerBound].allSatisfy(\.isNumber) {
            rest = rest[dot.upperBound...]
        }
        let trimmed = rest.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func refTint(_ value: String?) -> SidebarWorkspaceStatus.Tint? {
        guard let value, !value.isEmpty else { return nil }
        if let token = GroupColor(rawValue: value.lowercased()) ?? (value.lowercased() == "gray" ? .grey : nil) {
            return .palette(token)
        }
        guard value.hasPrefix("#") else { return nil }
        let digits = String(value.dropFirst())
        guard digits.count == 6 || digits.count == 8, let raw = UInt32(digits, radix: 16) else { return nil }
        return .rgba(digits.count == 6 ? raw << 8 | 0xFF : raw)
    }

    private static func refFolderTitle(_ folder: String) -> String {
        if folder.isEmpty { return Strings.noFolder }
        if folder == "~" || folder == "/" { return folder }
        return folder.split(separator: "/").last.map(String.init) ?? folder
    }

    // MARK: - 1. SidebarFilter & SidebarModel.isFiltering & folderLine

    @Test func sidebarFilterASCIIAndUnicodeParity() {
        var nodes1: [SidebarNode] = []
        let titles = [
            "Fix Sidebar Filter", "🚀 Deploy Prod", "Café Menu", "Straße Routing",
            "İnternational", "a\u{0301}Combining", "ＡＢＣ Fullwidth", "build-worker-42",
            "", "   ", "plain/path · dot", "alpha beta gamma",
        ]
        let dirs: [String?] = [nil, "", "~/Projects/cmux", "/tmp/café", "~/work/Backend", "/Users/dev/🚀"]
        let branches: [String?] = [nil, "", "main", "feat/sidebar-fast", "fix/naïve-bug", "release/v2.0"]
        let statuses: [String?] = [nil, "", "Running tests", "PR #90372 merged", "waiting on review", "🔥 hot"]
        var idx = 0
        for t in titles {
            for d in dirs {
                let b = branches[idx % branches.count]
                let st = statuses[idx % statuses.count]
                var ws = SidebarWorkspace(id: WorkspaceID("ws-\(idx)"), title: t)
                ws.directory = d
                ws.branch = b
                ws.status = st
                nodes1.append(.workspace(ws))
                idx += 1
            }
        }
        let groupWS = (0..<20).map { i -> SidebarWorkspace in
            var ws = SidebarWorkspace(id: WorkspaceID("gws-\(i)"), title: "Group Item \(i)")
            ws.directory = "~/repos/service-\(i % 4)"
            ws.branch = i.isMultiple(of: 2) ? "feat/wave31a" : "main"
            ws.status = i.isMultiple(of: 3) ? "CI green" : nil
            return ws
        }
        let group = SidebarGroup(id: GroupID("grp-1"), name: "Services", workspaces: groupWS)
        let item = SidebarListItem(id: "itm-1", ref: .url("https://example.com"), title: "Docs")
        let sections = [
            SidebarSection(kind: .pinned, nodes: Array(nodes1.prefix(20))),
            SidebarSection(kind: .machine(SidebarMachine(id: MachineID("m1"), name: "Local", kind: .local)),
                           nodes: Array(nodes1.dropFirst(20)) + [.group(group), .item(item)]),
        ]

        let queries = [
            "", "   ", "\t\n\r ", "\u{00A0}\u{2003}\u{3000}",
            "fix", "SIDEBAR filter", "cmux main", "feat/wave31a ci",
            "cafe", "café", "strasse", "straße", "naive", "naïve",
            "abc", "ＡＢＣ", "international", "İnternational",
            "🚀", "🔥 hot", "·", "main ·", "cmux · main",
            "\u{0301}", "a\u{0301}", "nonexistent-xyz-token",
            "group item 12", "90372", "deploy prod", "worker-42",
        ]
        for query in queries {
            let expected = Self.refFilterMatches(query, in: sections)
            let actual = SidebarFilter.matches(query, in: sections)
            #expect(actual == expected, "Mismatch for query: \(query.debugDescription)")
            #expect(SidebarFilter.isActive(query) == (expected != nil), "isActive mismatch for query: \(query.debugDescription)")
        }

        // Verify all 128 ASCII bytes for isActive.
        for b: UInt8 in 0..<128 {
            let s = String(UnicodeScalar(b))
            let expectedActive = !s.split(whereSeparator: \.isWhitespace).isEmpty
            #expect(SidebarFilter.isActive(s) == expectedActive)
        }

        // Verify folderLine across nil/empty/non-empty combinations.
        for d in [nil, "", "~/cmux"] {
            for b in [nil, "", "main"] {
                var ws = SidebarWorkspace(id: WorkspaceID("fl"), title: "T")
                ws.directory = d
                ws.branch = b
                let expectedParts = [d, b].compactMap { $0?.isEmpty == false ? $0 : nil }
                let expected = expectedParts.isEmpty ? nil : expectedParts.joined(separator: WorkspaceRowContent.separator)
                #expect(ws.folderLine == expected)
            }
        }
    }

    @Test @MainActor func modelIsFilteringMatchesFilterMatchesPresence() {
        let ws = SidebarWorkspace(id: WorkspaceID("w1"), title: "Alpha")
        let model = SidebarModel(sections: [SidebarSection(kind: .pinned, nodes: [.workspace(ws)])])
        for q in ["", "   ", "\t\n", "\u{00A0}", "a", "alpha", "zzz"] {
            model.filterText = q
            #expect(model.isFiltering == (model.filterMatches != nil))
        }
    }

    // MARK: - 2. SidebarGroup.loadingActivity, aggregateActivity, named

    @Test func groupActivityMatchesStatusStackOracle() {
        let states: [StatusIndicatorState] = [
            .idle, .paused(progress: nil), .paused(progress: 0.3), .success, .working(progress: nil), .working(progress: 0.4),
            .busy(progress: nil), .busy(progress: 0.7), .waiting, .error,
        ]
        let combos: [[(String, StatusIndicatorState)]] = [
            [],
            [("w1", .idle), ("w2", .idle)],
            [("w2", .busy(progress: nil)), ("w1", .working(progress: nil))],
            [("w1", .working(progress: nil)), ("w2", .busy(progress: 0.5))],
            [("w2", .busy(progress: 0.2)), ("w1", .working(progress: 0.8))],
            [("w3", .paused(progress: nil)), ("w2", .success), ("w1", .idle)],
            [("w2", .waiting), ("w1", .busy(progress: 0.9)), ("w3", .error)],
            [("w2", .waiting), ("w1", .working(progress: nil))],
            states.enumerated().map { ("ws-\(9 - $0.offset)", $0.element) },
            states.enumerated().map { ("ws-\($0.offset)", $0.element) },
        ]
        for combo in combos {
            let workspaces = combo.map { id, st -> SidebarWorkspace in
                var ws = SidebarWorkspace(id: WorkspaceID(id), title: id)
                ws.activity = st
                return ws
            }
            let group = SidebarGroup(id: GroupID("g"), name: "G", workspaces: workspaces)
            let refLoading = StatusStack.resolve(workspaces.filter {
                switch $0.activity {
                case .busy, .working: true
                default: false
                }
            }.map { StatusReport(id: $0.id.rawValue, source: .explicit, state: $0.activity, style: $0.activityStyle) }).state
            let refAggregate = StatusStack.resolve(
                workspaces.map { StatusReport(id: $0.id.rawValue, source: .explicit, state: $0.activity, style: $0.activityStyle) }
            ).state
            #expect(group.loadingActivity == refLoading)
            #expect(group.aggregateActivity == refAggregate)
        }

        for name in ["", "   ", "\t\r\n", "\u{00A0}", "Work", "  Work  ", "🚀"] {
            let expected = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? String(localized: "sidebar.group.newName", defaultValue: "New Group", bundle: .localizedModule)
                : name
            #expect(SidebarGroup.named(name) == expected)
        }
    }

    // MARK: - 3. SidebarWorkspaceStatus Tint, trim, searchText

    @Test func workspaceStatusTintTrimAndSearchTextParity() {
        let tintInputs: [String?] = [
            nil, "", " ", "red", "RED", "Red", "grey", "gray", "GRAY", "Grey",
            "blue", "yellow", "green", "pink", "purple", "cyan", "orange",
            "pin\u{212A}", "facade", "unknown", "#", "#12345", "#1234567", "#123456789",
            "#000000", "#ffffff", "#FF00AA", "#3D7BFF", "#3D7BFF80", "#+12345", "#+1234567",
            "#-12345", "#GGGGGG", "#12345G", "#123456\u{0301}", " #3D7BFF", "#3D7BFF ",
        ]
        for input in tintInputs {
            #expect(SidebarWorkspaceStatus.Tint(input) == Self.refTint(input), "Tint mismatch for \(String(describing: input))")
        }

        let trimInputs = [
            "", " ", "\t\r\n\u{000B}\u{000C}", "hello", "  hello  ", "\n\thello world\r\n",
            "\u{00A0}nbsp\u{00A0}", "🚀 rocket ", " \u{2003}wide\u{3000}", "a",
        ]
        for s in trimInputs {
            let entry = SidebarWorkspaceStatus.Entry(key: "k", text: s)
            let expectedTrim = s.trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(entry.displayText == (expectedTrim.isEmpty ? "k" : expectedTrim))
            let status = SidebarWorkspaceStatus(progressLabel: s)
            #expect(status.progressLabel == (expectedTrim.isEmpty ? nil : expectedTrim))
        }

        // Verify searchText across 0, 1, and multiple parts.
        #expect(SidebarWorkspaceStatus().searchText == "")
        #expect(SidebarWorkspaceStatus(entries: [.init(key: "a", text: "alpha")]).searchText == "alpha")
        #expect(SidebarWorkspaceStatus(log: .init(level: .info, text: "logged")).searchText == "logged")
        #expect(SidebarWorkspaceStatus(progressLabel: " 50% ").searchText == "50%")
        let full = SidebarWorkspaceStatus(
            entries: [.init(key: "k1", text: "  "), .init(key: "k2", text: " ok ")],
            log: .init(level: .warning, text: "warn"),
            progressLabel: "step 2"
        )
        #expect(full.searchText == "k1 ok warn step 2")
    }

    // MARK: - 4. SidebarAgentSignature request & accentRGB

    @Test func agentSignatureRequestAndAccentRGBParity() throws {
        let idBatches: [[String]] = [
            [],
            ["s1"],
            ["a/b", "x\"y\\z\n\t\r\u{0008}\u{000C}\u{0000}\u{001F}", "emoji-🚀-日本語"],
            (0..<600).map { "sess_\($0)" },
        ]
        for (idx, ids) in idBatches.enumerated() {
            let reqID = idx == 0 ? 0 : (idx == 1 ? -7 : idx * 42)
            let actual = SidebarAgentSignature.request(ids, id: reqID)
            #expect(actual.last == 0x0A)
            let parsed = try #require(try JSONSerialization.jsonObject(with: actual) as? [String: Any])
            #expect(parsed["jsonrpc"] as? String == "2.0")
            #expect(parsed["id"] as? Int == reqID)
            #expect(parsed["method"] as? String == "session/signature")
            let sent = (parsed["params"] as? [String: Any])?["sessionIds"] as? [String]
            #expect(sent == Array(ids.prefix(SidebarAgentSignature.batchLimit)))
        }

        let accents = [
            "", "#", "#3D7BFF", "3D7BFF", "#000000", "#ffffff", "#+12345", "+12345",
            "#-12345", "#12345", "#1234567", "#12345678", "#GGGGGG", "blue", "#3D7BF\u{0301}",
        ]
        for accent in accents {
            let sig = SidebarAgentSignature(seed: 0, variant: "", accent: accent, drift: 1, dots: [])
            let hex = accent.hasPrefix("#") ? accent.dropFirst() : Substring(accent)
            let expected: (Double, Double, Double)? = (hex.count == 6 ? UInt32(hex, radix: 16) : nil).map {
                (Double(($0 >> 16) & 0xFF) / 255, Double(($0 >> 8) & 0xFF) / 255, Double($0 & 0xFF) / 255)
            }
            let actual = sig.accentRGB
            #expect((actual == nil) == (expected == nil), "accentRGB nil mismatch for \(accent.debugDescription)")
            if let a = actual, let e = expected {
                #expect(abs(a.red - e.0) < 1e-12 && abs(a.green - e.1) < 1e-12 && abs(a.blue - e.2) < 1e-12)
            }
        }
    }

    // MARK: - 5. SidebarPriorityFilterBar single-pass parity

    @Test func priorityFilterBarCountsParity() {
        let allStates: [SidebarPriorityEntry.State] = [
            .needsYou, .done, .failed, .lost, .ciFailing, .working(since: nil), .working(since: Date()), .idle,
        ]
        for count in [0, 1, 7, 137] {
            let entries = (0..<count).map { i in
                SidebarPriorityEntry(id: "e-\(i)", title: "Entry \(i)", state: allStates[i % allStates.count])
            }
            let bar = SidebarPriorityFilterBar(selected: .unread, all: entries)
            for filter in SidebarPriorityFilter.allCases {
                #expect(bar.count(filter) == entries.count(where: filter.includes))
            }
            #expect(bar.attention == entries.count(where: \.needsAttention))
            #expect(bar.markable == entries.count(where: \.canMarkRead))
        }
    }

    // MARK: - 6. chiefTaskTitle, SidebarFolderTitle, SidebarLayout.names

    @Test func chiefTaskTitleFolderTitleAndGroupNamesParity() {
        let titles = [
            "", "   ", "\t\n ", "a3 · Fix bug", "  \t a123 ·   Build  ", "a · Keep",
            "a3 ·   ", "\u{00A0}a5 · Task\u{00A0}", "a\u{0661} · Arabic", "Regular title",
            "a0 · Zero", "a12 · a34 · Nested", "  \n a7 · Multi\nline  ", "a12x · NotDigits",
            "🚀 Launch", "a9 · 🚀 Launch  ",
        ]
        for t in titles {
            #expect(t.chiefTaskTitle == Self.refChiefTaskTitle(t), "chiefTaskTitle mismatch for \(t.debugDescription)")
        }

        let folders = [
            "", "/", "~", "///", "/Users/leo/Projects/cmux", "/a/b/c///", "single",
            "///leading", "/path/café/sub", "/\u{0301}foo", "/a/b/", "a/b",
        ]
        for f in folders {
            #expect(SidebarFolderTitle.title(f) == Self.refFolderTitle(f), "folderTitle mismatch for \(f.debugDescription)")
        }

        let namePairs: [(String, String)] = [
            ("", ""), ("   ", "   "), ("Work", "Work"), ("  Work\n", "\tWork  "),
            ("Work", "Other"), ("\u{00A0}Work", "Work\u{00A0}"), ("🚀", "  🚀  "), ("A", "a"),
        ]
        for (gName, wTitle) in namePairs {
            let group = SidebarGroup(id: GroupID("g"), name: gName, workspaces: [])
            let refTrim = gName.trimmingCharacters(in: .whitespacesAndNewlines)
            let expected = !refTrim.isEmpty && wTitle.trimmingCharacters(in: .whitespacesAndNewlines) == refTrim
            #expect(SidebarLayout.names(group, wTitle) == expected)
        }
    }

    // MARK: - 7. Layout passes: withoutArchived, listingEachWorkspaceOnce, treeChildren/treeOrder, WorkspaceOrder, Membership

    @Test func layoutAndMembershipFastPathsParity() {
        let m1 = SidebarMachine(id: MachineID("m1"), name: "M1", kind: .local)
        let m2 = SidebarMachine(id: MachineID("m2"), name: "M2", kind: .cloud)

        // withoutArchived: zero-archived fast path + mixed archived/active/subgroups
        var live1 = SidebarWorkspace(id: WorkspaceID("w1"), title: "Live 1")
        var arch1 = SidebarWorkspace(id: WorkspaceID("w2"), title: "Arch 1"); arch1.isArchived = true
        var archActive = SidebarWorkspace(id: WorkspaceID("w3"), title: "Arch Active"); archActive.isArchived = true
        let cleanSections = [SidebarSection(kind: .machine(m1), nodes: [.workspace(live1)])]
        #expect(SidebarLayout.withoutArchived(cleanSections, keeping: nil) == cleanSections)

        var parentGrp = SidebarGroup(id: GroupID("p"), name: "P", workspaces: [])
        var childArch = SidebarGroup(id: GroupID("c1"), name: "C1", workspaces: [arch1])
        childArch.parent = parentGrp.id
        var childActive = SidebarGroup(id: GroupID("c2"), name: "C2", workspaces: [archActive])
        childActive.parent = parentGrp.id
        var archGrp = SidebarGroup(id: GroupID("ag"), name: "AG", workspaces: [live1])
        archGrp.isArchived = true
        parentGrp.depth = 0; childArch.depth = 1; childActive.depth = 1
        let mixed = [SidebarSection(kind: .machine(m1), nodes: [
            .workspace(arch1), .workspace(archActive), .group(parentGrp), .group(childArch), .group(childActive), .group(archGrp),
        ])]
        let filteredArch = SidebarLayout.withoutArchived(mixed, keeping: archActive.id)
        let keptIDs = filteredArch[0].nodes.map(\.id)
        #expect(keptIDs == [.workspace(archActive.id), .group(parentGrp.id), .group(childActive.id)])

        // listingEachWorkspaceOnce: clean fast path + cross-section & intra-section duplicates
        let noDup = [
            SidebarSection(kind: .machine(m1), nodes: [.workspace(live1)]),
            SidebarSection(kind: .machine(m2), nodes: [.workspace(arch1)]),
        ]
        #expect(SidebarLayout.listingEachWorkspaceOnce(noDup) == noDup)

        let dup = [
            SidebarSection(kind: .machine(m1), nodes: [.workspace(live1), .workspace(live1)]),
            SidebarSection(kind: .machine(m2), nodes: [.group(SidebarGroup(id: GroupID("g2"), name: "G2", workspaces: [live1, arch1]))]),
        ]
        let deduped = SidebarLayout.listingEachWorkspaceOnce(dup)
        #expect(deduped[0].nodes.count == 1)
        #expect(deduped[1].workspaces.map(\.id) == [arch1.id])

        // treeChildren & treeOrder: depth-1, deep chain, self-cycle, 2-cycle, missing parent, skipped
        let ids: [WorkspaceID?] = [
            WorkspaceID("root"), WorkspaceID("c1"), WorkspaceID("c2"), WorkspaceID("gc1"),
            WorkspaceID("self"), WorkspaceID("cycA"), WorkspaceID("cycB"), WorkspaceID("orphan"), nil,
        ]
        let parents: [WorkspaceID: WorkspaceID] = [
            WorkspaceID("c1"): WorkspaceID("root"),
            WorkspaceID("c2"): WorkspaceID("root"),
            WorkspaceID("gc1"): WorkspaceID("c1"),
            WorkspaceID("self"): WorkspaceID("self"),
            WorkspaceID("cycA"): WorkspaceID("cycB"),
            WorkspaceID("cycB"): WorkspaceID("cycA"),
            WorkspaceID("orphan"): WorkspaceID("missing"),
        ]
        let children = SidebarLayout.treeChildren(ids, parents: parents)
        #expect(children[WorkspaceID("root")] == [1, 2])
        #expect(children[WorkspaceID("c1")] == [3])
        #expect(children[WorkspaceID("self")] == nil)
        #expect(children[WorkspaceID("cycA")] == nil)
        #expect(children[WorkspaceID("cycB")] == nil)
        let order = SidebarLayout.treeOrder(ids, parents: parents, collapsed: [WorkspaceID("c1")], skipped: [8])
        #expect(order.map(\.index) == [0, 1, 2, 4, 5, 6, 7])
        #expect(order.map(\.depth) == [0, 1, 1, 0, 0, 0, 0])

        // SidebarWorkspaceOrder
        let wsOrder = SidebarWorkspaceOrder(dup)
        #expect(wsOrder.ids == [live1.id, arch1.id])
        #expect(wsOrder.position(of: live1.id) == 0)
        #expect(wsOrder.position(of: arch1.id) == 1)

        // withoutPlaceholders + pinnedGroupsFirst
        #expect(SidebarSection.withoutPlaceholders(noDup) == noDup)
        var pending = SidebarWorkspace(id: WorkspaceID("pend"), title: "New")
        pending.rowState = .creating
        let withPend = [SidebarSection(kind: .machine(m1), nodes: [.workspace(live1), .workspace(pending)])]
        #expect(SidebarSection.withoutPlaceholders(withPend)[0].workspaces.map(\.id) == [live1.id])

        let unpinnedGrp = SidebarGroup(id: GroupID("u"), name: "U", isPinned: false, workspaces: [live1])
        let pinnedGrp = SidebarGroup(id: GroupID("p"), name: "P", isPinned: true, workspaces: [arch1])
        let sec = SidebarSection(kind: .machine(m1), nodes: [.group(unpinnedGrp), .group(pinnedGrp)])
        #expect(sec.pinnedGroupsFirst.nodes.map(\.id) == [.group(pinnedGrp.id), .group(unpinnedGrp.id)])
        #expect(sec.pinnedGroupsFirst.pinnedGroupsFirst.nodes.map(\.id) == [.group(pinnedGrp.id), .group(unpinnedGrp.id)])

        // SidebarDocProjection.listItem scheme check
        let httpItem = SidebarDocItem(id: "u1", section: "s", body: .url("HTTP://example.com/a", title: "Ex"))
        let httpsItem = SidebarDocItem(id: "u2", section: "s", body: .url("https://[::1]:8080/b", title: "V6"))
        let ftpItem = SidebarDocItem(id: "u3", section: "s", body: .url("ftp://example.com/c", title: "Ftp"))
        #expect(SidebarDocProjection.listItem(httpItem).iconAddress == "HTTP://example.com/favicon.ico")
        #expect(SidebarDocProjection.listItem(httpsItem).iconAddress == "https://[::1]:8080/favicon.ico")
        #expect(SidebarDocProjection.listItem(ftpItem).iconAddress == nil)
    }
}
