import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// The Workspaces list's order contract (Aziz, 2026-12-03: "workspaces and workspace group order that
/// isn't in Needs You should be exactly the same as in Mac"): given the Mac's sidebar document, the
/// list's Workspaces part (Group by None) is that document's machine section, header for header and
/// row for row, with the pinned rows in Pinned and the rows needing you in Needs You left out. Every
/// group keeps its header at its Mac place, also one with no workspace yet and one whose every row
/// needs you (the phone drew both after every row). Pinned and Needs You keep their own order.
///
/// The whole path the app takes is checked: the document parsed (`SidebarArrangement.document`),
/// applied to the daemon's rows in the daemon's order (`apply`, the groups and places it returns, as
/// `DaemonTree.groups` keeps them), the inbox (`WorkspaceInbox`), its runs and the headers placed
/// between them (`WorkspaceListGrouping.arrange`, `place`), as `WorkspacesList` builds its model.
/// Any later list (the rewrite steps of I40) must pass it too.
@Suite struct WorkspacesMacOrderContractTests {
    static let macs = [MacDevice(id: "m", name: "Studio", isOnline: true)]

    /// One top-level entry of the Mac's machine section.
    enum Top {
        case loose(String)
        case group(String, collapsed: Bool, members: [String])
    }

    /// A `sidebar.get` reply: `tops` in the machine section of registry `reg`, `pinned` in Pinned.
    static func document(_ tops: [Top], pinned: [String] = []) -> [String: Any] {
        func key(_ n: Int) -> String { String(format: "k%05d", n) }
        func workspace(_ id: String, section: String, order: String, parent: String? = nil) -> [String: Any] {
            var row: [String: Any] = ["id": "itm_w_reg_ws_\(id)", "section": section, "order": order,
                                      "body": ["type": "workspace", "ref": ["session_id": "reg", "workspace_id": "ws_\(id)"]]]
            if let parent { row["parent"] = parent }
            return row
        }
        var items: [[String: Any]] = []
        for (n, id) in pinned.enumerated() { items.append(workspace(id, section: "sec_pinned", order: key(n))) }
        for (n, top) in tops.enumerated() {
            switch top {
            case .loose(let id):
                items.append(workspace(id, section: "sec_m_reg", order: key(n)))
            case let .group(id, collapsed, members):
                items.append(["id": "itm_g_\(id)", "section": "sec_m_reg", "order": key(n),
                              "body": ["type": "group", "name": id.uppercased(), "collapsed": collapsed]])
                for (m, member) in members.enumerated() {
                    items.append(workspace(member, section: "sec_m_reg", order: key(m), parent: "itm_g_\(id)"))
                }
            }
        }
        return ["ok": true, "result": ["revision": "1", "sections": [], "items": items]]
    }

    /// The daemon's rows (`ids` in the daemon's order), those in `needsYou` asking for the person.
    static func rows(_ ids: [String], needsYou: Set<String> = []) -> [Workspace] {
        ids.map { id in
            var ws = Workspace(id: id, macID: "m", title: id, directory: "~", tabs: [], lastActivityAt: Date(timeIntervalSince1970: 1000),
                               needsAttention: needsYou.contains(id))
            ws.resourceID = "ws_\(id)"
            return ws
        }
    }

    /// What the list draws for `document` over `daemon` (the daemon's rows in its order): the inbox,
    /// and its Workspaces part, `#id` for a group's header and the id of each row shown under it.
    static func drawn(_ document: [String: Any], daemon: [Workspace]) throws -> (inbox: WorkspaceInbox, part: [String]) {
        let doc = try #require(SidebarArrangement.document(document))
        let arrangement = SidebarArrangement(pins: doc.pins, documentItems: doc.items, documentRows: doc.rows, documentGroups: doc.groups)
        var workspaces = daemon
        let groups = arrangement.apply(to: &workspaces, registryID: "reg", legacyPinned: [])
        let inbox = WorkspaceInbox(scope: .all, macs: macs, workspaces: workspaces)
        let shown = Set(inbox.recentSections.compactMap(\.group?.id))
        let sections = WorkspaceListGrouping.place(["m": groups.filter { !shown.contains($0.id) }],
                                                   in: WorkspaceListGrouping.arrange(inbox.recentSections, by: .none))
        var part: [String] = []
        for section in sections {
            if let group = section.group { part.append("#\(group.id)") }
            if section.group?.isCollapsed != true { part += section.workspaces.map(\.id) }
        }
        return (inbox, part)
    }

    /// The Mac's sidebar as the contract reads it: every group's header, and each row not in Needs You
    /// under it unless the group is folded.
    static func expected(_ tops: [Top], needsYou: Set<String>) -> [String] {
        var out: [String] = []
        for top in tops {
            switch top {
            case .loose(let id):
                if !needsYou.contains(id) { out.append(id) }
            case let .group(id, collapsed, members):
                out.append("#\(id)")
                if !collapsed { out += members.filter { !needsYou.contains($0) } }
            }
        }
        return out
    }

    /// Loose rows, an open group with a row needing you, a group with no workspace between loose rows,
    /// a folded group, a group whose only row needs you, and an empty group last; one pinned row.
    /// The daemon lists them in another order.
    @Test func theWorkspacesPartIsTheMacsSidebarOrder() throws {
        let tops: [Top] = [
            .loose("a"), .group("g1", collapsed: false, members: ["b", "c", "d"]), .group("gempty", collapsed: false, members: []),
            .loose("e"), .group("g2", collapsed: true, members: ["f", "g"]), .group("g3", collapsed: false, members: ["h"]),
            .loose("i"), .group("glast", collapsed: false, members: []),
        ]
        let needsYou: Set<String> = ["c", "h"]
        let daemon = Self.rows(["i", "p", "h", "a", "g", "f", "e", "d", "c", "b"], needsYou: needsYou)
        let (inbox, part) = try Self.drawn(Self.document(tops, pinned: ["p"]), daemon: daemon)
        #expect(part == Self.expected(tops, needsYou: needsYou))
        #expect(part == ["a", "#g1", "b", "d", "#gempty", "e", "#g2", "#g3", "i", "#glast"])
        #expect(inbox.pinned.map(\.id) == ["p"])
        #expect(Set(inbox.needsYou.map(\.id)) == needsYou)
    }

    /// A group with no workspace before the first row, and right before another group, keeps its place.
    @Test func anEmptyGroupBeforeEveryRowOrAnotherGroupStaysThere() throws {
        let tops: [Top] = [.group("g0", collapsed: false, members: []), .group("g1", collapsed: false, members: ["a"]),
                           .group("g2", collapsed: false, members: []), .group("g3", collapsed: false, members: ["b"]), .loose("c")]
        let (_, part) = try Self.drawn(Self.document(tops), daemon: Self.rows(["c", "b", "a"]))
        #expect(part == ["#g0", "#g1", "a", "#g2", "#g3", "b", "c"])
    }

    /// Two Macs: each Mac's groups with no row stay with that Mac, never in the other's rows.
    @Test func headersWithoutRowsStayWithTheirMac() {
        func row(_ id: String, mac: String, place: Int) -> Workspace {
            var ws = Workspace(id: id, macID: mac, title: id, directory: "~", tabs: [], lastActivityAt: Date(timeIntervalSince1970: 0))
            ws.sidebarIndex = place
            return ws
        }
        let sections = [WorkspaceListGrouping.Section(id: "loose-m-0", macID: "m", group: nil, folder: nil,
                                                      workspaces: [row("m0", mac: "m", place: 0), row("m1", mac: "m", place: 1)]),
                        WorkspaceListGrouping.Section(id: "loose-n-0", macID: "n", group: nil, folder: nil,
                                                      workspaces: [row("n0", mac: "n", place: 0), row("n1", mac: "n", place: 1)])]
        let waiting = ["m": [MacWorkspaceGroup(id: "mlast", name: "", index: 1, topIndex: 2), MacWorkspaceGroup(id: "mmid", name: "", index: 0, topIndex: 1)],
                       "n": [MacWorkspaceGroup(id: "nfirst", name: "", topIndex: 0)]]
        let placed = WorkspaceListGrouping.place(waiting, in: sections)
        #expect(placed.map { $0.group.map { "#\($0.id)" } ?? $0.workspaces.map(\.id).joined(separator: ",") }
                == ["m0", "#mmid", "m1", "#mlast", "#nfirst", "n0,n1"])
        #expect(Set(placed.map(\.id)).count == placed.count, "two sections share an id")
    }

    /// The stress mix (`stress.mockAgents`): 520 workspaces in 8 groups and loose rows, rows asking for
    /// the person and answered all the time, and the Mac reordering rows and groups every 40 changes.
    /// After every change the Workspaces part is the Mac's sidebar order.
    @Test func theStressMixKeepsTheMacsOrderAfterEveryChange() throws {
        var rng = MacOrderRandom(seed: 0x49)
        let ids = (0..<520).map { String(format: "s%03d", $0) }
        var tops: [Top] = []
        var groupMembers: [[String]] = Array(repeating: [], count: 8)
        var loose: [String] = []
        for (n, id) in ids.enumerated() {
            if n % 5 == 4 { loose.append(id) } else { groupMembers[(n / 3) % 7].append(id) }  // group 7 stays empty
        }
        for g in 0..<8 {
            tops.append(.group("g\(g)", collapsed: g == 3, members: groupMembers[g]))
            for id in loose.prefix(13 * (g + 1)).suffix(13) { tops.append(.loose(id)) }
        }
        tops += loose.dropFirst(13 * 8).map { Top.loose($0) }
        var needsYou: Set<String> = []
        var daemonOrder = ids.shuffled(using: &rng)
        for tick in 0..<240 {
            // A few rows start or stop asking for the person.
            for _ in 0..<3 {
                let id = ids[Int(rng.next() % UInt64(ids.count))]
                if needsYou.contains(id) { needsYou.remove(id) } else { needsYou.insert(id) }
            }
            if tick % 40 == 39 {
                // The Mac reorders: a group moves, a loose row moves, a group's rows turn around; the
                // daemon's order is its own.
                let from = Int(rng.next() % UInt64(tops.count)), to = Int(rng.next() % UInt64(tops.count))
                tops.insert(tops.remove(at: from), at: to)
                if let g = tops.firstIndex(where: { if case .group(_, _, let m) = $0 { return m.count > 1 } else { return false } }),
                   case let .group(id, collapsed, members) = tops[g] {
                    tops[g] = .group(id, collapsed: collapsed, members: members.reversed())
                }
                daemonOrder.shuffle(using: &rng)
            }
            let (_, part) = try Self.drawn(Self.document(tops), daemon: Self.rows(daemonOrder, needsYou: needsYou))
            let want = Self.expected(tops, needsYou: needsYou)
            guard part == want else {
                let at = zip(part, want).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? min(part.count, want.count)
                Issue.record("tick \(tick): the list left the Mac's order at entry \(at): \(part.dropFirst(at).prefix(4)) vs \(want.dropFirst(at).prefix(4))")
                return
            }
        }
    }
}

/// A seeded generator (SplitMix64), so the stress mix is the same on every run.
private struct MacOrderRandom: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
