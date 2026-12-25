import Foundation
import Testing
@testable import CmuxMobileModel

/// The iPhone's Pinned rows are the Mac's Pinned section: the workspaces at the top level of the
/// Pinned band, in the band's order. A member pinned inside its group (`extra.pinned`) stays in its
/// group with its pin mark, as the Mac draws it, and a member of a pinned group is not pinned by that
/// (plans/cmux-next/pinning-DESIGN.md rule 6): it lists under its group.
@Suite struct MacPinnedParityTests {
    /// The captured Mac: the phone's Pinned is the Mac's Pinned section, row for row: the daemon's
    /// pinned list without the members pinned inside a group.
    @Test func phonePinnedIsTheMacsPinnedSection() throws {
        let capture = MacPinnedCapture.pinnedGroupsAndGroupPins
        let phone = try capture.phone()
        let root = try capture.rootPinned()
        #expect(phone.pinned == root)
        #expect(phone.pinned.count == 2)
        // The capture holds pins inside groups, and none of them lists in Pinned.
        #expect(capture.daemonPinned.count > root.count)
    }

    /// The captured Mac: every other live workspace lists in Workspaces, the pinned groups' members
    /// under their group and the pins inside a group in it with their mark, in the daemon's order.
    @Test func phoneRowsAreTheDaemonsOrderWithoutTheBandPins() throws {
        let capture = MacPinnedCapture.pinnedGroupsAndGroupPins
        let phone = try capture.phone()
        let pinned = Set(try capture.rootPinned())
        #expect(phone.rows.map(\.id) == capture.daemonOrder.filter { !pinned.contains($0) })
        let groupPins = Set(capture.daemonPinned).subtracting(pinned)
        #expect(!groupPins.isEmpty)
        #expect(phone.rows.filter { groupPins.contains($0.id) }.allSatisfy { $0.group != nil && $0.isPinnedInGroup && !$0.isPinned })
        // The pinned groups' live members (the rows an iPhone showed as pinned) keep their group.
        let doc = try capture.document()
        let inPinnedGroups = Set(doc.items.filter { $0["section"] as? String == "sec_pinned" && $0["parent"] != nil }
            .compactMap { (($0["body"] as? [String: Any])?["ref"] as? [String: Any])?["workspace_id"] as? String })
        let members = phone.rows.filter { inPinnedGroups.contains($0.id) }
        #expect(!members.isEmpty)
        #expect(members.allSatisfy { $0.group != nil && !$0.isPinned })
    }

    // MARK: - Each permutation, on a small document

    /// A pinned band row, a pinned group with members, and two machine groups, one member of each
    /// pinned inside it.
    static func sample(groupPins: [String: Bool] = ["gmail": true, "composer": true],
                       bandOrder: [String: String] = ["appstore": "WW", "browser": "X"],
                       bandGroupOrder: String = "e") -> [String: Any] {
        func ws(_ id: String, _ section: String, _ order: String, parent: String? = nil, extra: [String: Any]? = nil) -> [String: Any] {
            var item: [String: Any] = ["id": "itm_\(id)", "section": section, "order": order,
                                       "body": ["type": "workspace", "ref": ["session_id": "r", "workspace_id": id]]]
            if let parent { item["parent"] = parent }
            if let extra { item["extra"] = extra }
            return item
        }
        func group(_ id: String, _ section: String, _ order: String) -> [String: Any] {
            ["id": id, "section": section, "order": order, "body": ["type": "group", "name": id, "collapsed": false]]
        }
        let pin: (String) -> [String: Any]? = { groupPins[$0] == true ? ["pinned": true] : nil }
        let items: [[String: Any]] = [
            ws("closed", "sec_pinned", "W"),
            ws("appstore", "sec_pinned", bandOrder["appstore"] ?? "WW"),
            ws("browser", "sec_pinned", bandOrder["browser"] ?? "X"),
            group("itm_g_launch", "sec_pinned", bandGroupOrder),
            // Member keys rank only among their siblings: "G…" sorts before the band's "W…".
            ws("speed", "sec_pinned", "G", parent: "itm_g_launch"),
            ws("heat", "sec_pinned", "H", parent: "itm_g_launch"),
            ws("loose", "sec_m_r", "L"),
            group("itm_g_feedback", "sec_m_r", "M"),
            ws("gmail", "sec_m_r", "V", parent: "itm_g_feedback", extra: pin("gmail")),
            ws("other", "sec_m_r", "W", parent: "itm_g_feedback", extra: pin("other")),
            group("itm_g_ios", "sec_m_r", "N"),
            ws("composer", "sec_m_r", "1l", parent: "itm_g_ios", extra: pin("composer")),
            ws("tail", "sec_m_r", "0", parent: "itm_g_ios"),
        ]
        return ["revision": "1", "sections": [["id": "sec_pinned"], ["id": "sec_m_r"]], "items": items]
    }

    /// The live workspaces (the band's "closed" one is not).
    static let live = ["appstore", "browser", "speed", "heat", "loose", "gmail", "other", "composer", "tail"]

    static func phone(_ doc: [String: Any]) throws -> (pinned: [String], rows: [Workspace]) {
        let parsed = try #require(SidebarArrangement.document(doc))
        let arrangement = SidebarArrangement(rows: [], pins: parsed.pins, documentItems: parsed.items,
                                             documentRows: parsed.rows, documentGroups: parsed.groups)
        return MacPinnedCapture.arrange(arrangement, live: live, registryID: "r")
    }

    @Test func membersOfAPinnedGroupAreNotPinned() throws {
        let phone = try Self.phone(Self.sample())
        #expect(!phone.pinned.contains("speed") && !phone.pinned.contains("heat"))
        let speed = try #require(phone.rows.first { $0.id == "speed" })
        #expect(speed.group?.id == "launch")
    }

    @Test func pinnedIsOnlyTheBandsTopLevelWorkspaces() throws {
        #expect(try Self.phone(Self.sample()).pinned == ["appstore", "browser"])
    }

    /// A member pinned in its group stays in its group with its mark, and is no tile of the band.
    @Test func aGroupPinStaysInItsGroupWithItsMark() throws {
        let parsed = try #require(SidebarArrangement.document(Self.sample()))
        // The band's closed row is a pin too (the phone lists only live ones); no group member is.
        #expect(parsed.pins.map(\.value) == ["r:closed", "r:appstore", "r:browser"])
        let phone = try Self.phone(Self.sample())
        let gmail = try #require(phone.rows.first { $0.id == "gmail" })
        #expect(gmail.isPinnedInGroup && !gmail.isPinned && gmail.pinItemID == nil && gmail.group?.id == "feedback")
    }

    @Test func pinningOrUnpinningInsideAGroupNeverChangesPinned() throws {
        for pins in [[:], ["composer": true], ["gmail": true, "composer": true, "other": true]] as [[String: Bool]] {
            let phone = try Self.phone(Self.sample(groupPins: pins))
            #expect(phone.pinned == ["appstore", "browser"])
            for id in ["gmail", "other", "composer"] {
                let row = try #require(phone.rows.first { $0.id == id })
                #expect(row.isPinnedInGroup == (pins[id] == true) && row.group != nil)
            }
        }
    }

    @Test func reorderingTheBandReordersPinned() throws {
        let phone = try Self.phone(Self.sample(bandOrder: ["appstore": "Y", "browser": "X"]))
        #expect(phone.pinned == ["browser", "appstore"])
    }

    /// The pinned group's place in the band does not move a pinned row: its members' keys are not
    /// compared with the band's.
    @Test func aPinnedGroupsMemberKeysNeverMixWithTheBands() throws {
        for place in ["A", "WX", "z"] {
            #expect(try Self.phone(Self.sample(bandGroupOrder: place)).pinned == ["appstore", "browser"])
        }
    }

    @Test func workspacesListPinnedGroupsFirstThenTheMachineSection() throws {
        let phone = try Self.phone(Self.sample())
        #expect(phone.rows.map(\.id) == ["speed", "heat", "loose", "gmail", "other", "tail", "composer"])
    }
}

/// A Mac's `sidebar.get` items and `workspace list` (`MacPinnedCapture+*.swift`).
struct MacPinnedCapture: Sendable {
    let registryID: String
    let sections: String
    let items: String
    let workspaces: String

    private var listed: [(resource: String, pinned: Bool)] {
        workspaces.split(separator: "\n").map { line in
            let fields = line.split(separator: " ")
            return (String(fields[0]), fields[1] == "1")
        }
    }

    /// The daemon's display order of the live workspaces.
    var daemonOrder: [String] { listed.map(\.resource) }
    /// `workspace list --pinned true`, in the daemon's order (pins inside groups too).
    var daemonPinned: [String] { listed.filter(\.pinned).map(\.resource) }

    /// The Mac's Pinned section: the daemon's pinned list without the members pinned inside a group.
    func rootPinned() throws -> [String] {
        let grouped = Set(try document().items.filter { $0["parent"] != nil }
            .compactMap { (($0["body"] as? [String: Any])?["ref"] as? [String: Any])?["workspace_id"] as? String })
        return daemonPinned.filter { !grouped.contains($0) }
    }

    func document() throws -> (reply: [String: Any], items: [[String: Any]]) {
        let items = try items.split(separator: "\n").map { line in
            try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        }
        let sections = try #require(try JSONSerialization.jsonObject(with: Data(sections.utf8)) as? [[String: Any]])
        return (["revision": "1", "sections": sections, "items": items], items)
    }

    /// The phone's Pinned (by pin place) and Workspaces rows (by sidebar place) for this Mac.
    func phone() throws -> (pinned: [String], rows: [Workspace]) {
        let parsed = try #require(SidebarArrangement.document(try document().reply))
        let arrangement = SidebarArrangement(rows: [], pins: parsed.pins, documentItems: parsed.items,
                                             documentRows: parsed.rows, documentGroups: parsed.groups)
        return Self.arrange(arrangement, live: daemonOrder, registryID: registryID)
    }

    /// `live` resources as the phone's workspaces (daemon key = resource id), arranged as the
    /// Workspaces inbox orders one Mac: Pinned by pin place, the rest by sidebar place.
    static func arrange(_ arrangement: SidebarArrangement, live: [String], registryID: String) -> (pinned: [String], rows: [Workspace]) {
        var list = live.map { id in
            var ws = Workspace(id: id, macID: "mac", title: id, directory: "~", tabs: [], lastActivityAt: Date(timeIntervalSince1970: 0))
            ws.resourceID = id
            return ws
        }
        arrangement.apply(to: &list, registryID: registryID, legacyPinned: [])
        let daemon = Dictionary(uniqueKeysWithValues: live.enumerated().map { ($1, $0) })
        // The Workspaces inbox's Pinned: the band's tiles (`isPinned`).
        let pinned = list.filter(\.isPinned)
            .sorted { ($0.pinIndex ?? .max, daemon[$0.id] ?? 0) < ($1.pinIndex ?? .max, daemon[$1.id] ?? 0) }
        let rows = list.filter { !$0.isPinned }
            .sorted { ($0.sidebarIndex ?? .max, daemon[$0.id] ?? 0) < ($1.sidebarIndex ?? .max, daemon[$1.id] ?? 0) }
        return (pinned.map(\.id), rows)
    }
}
