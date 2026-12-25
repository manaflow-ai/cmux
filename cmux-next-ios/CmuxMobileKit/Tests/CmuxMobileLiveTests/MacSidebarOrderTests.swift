import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileLive

/// The iPhone's Workspaces list against a Mac's own replies (`MacSidebarCapture`): the phone reads
/// `list-workspaces`, `list-personal`, `sidebar.get` and `sidebar_layout.get`, and its Pinned and
/// Workspaces rows must be the Mac sidebar's, row for row, groups in place. The Mac's order here is
/// read straight off the sidebar document, not through the phone's rule.
@Suite struct MacSidebarOrderTests {
    static let captures: [String: MacSidebarCapture] = [
        "liveNightly": .liveNightly,
        "arrangedOnTheMac": .arrangedOnTheMac,
    ]

    @Test(arguments: ["liveNightly", "arrangedOnTheMac"])
    func phoneOrderMatchesTheMacSidebarRowForRow(_ name: String) throws {
        let replies = MacSidebarReplies(try #require(Self.captures[name]))
        let arrangement = WorkspaceSync.arrangement(personal: replies.personal, layout: replies.layout,
                                                    document: replies.document)
        let phone = replies.phoneOrder(arrangement)
        let mac = replies.macOrder()
        #expect(phone.pinned == mac.pinned)
        #expect(phone.rows.count == mac.rows.count)
        for (row, (got, want)) in zip(phone.rows, mac.rows).enumerated() {
            #expect(got == want, "row \(row + 1): the phone shows \(got), the Mac \(want)")
        }
        // Each capture has what the old order got wrong somewhere: groups and pins.
        #expect(Set(mac.rows.compactMap(\.group)).count == 2)
        #expect(!mac.pinned.isEmpty)
    }

    /// The arranged capture is one the order from `list-personal` and the frozen layout gets wrong
    /// (a dragged group, an unpin the legacy flag outlives, a pin made after the switch), so the test
    /// above would fail without the document.
    @Test func theArrangedCaptureNeedsTheDocument() {
        let replies = MacSidebarReplies(.arrangedOnTheMac)
        let old = replies.phoneOrder(WorkspaceSync.arrangement(personal: replies.personal, layout: replies.layout))
        let mac = replies.macOrder()
        #expect(old.pinned != mac.pinned || old.rows != mac.rows)
    }
}

/// One Mac's replies, as lines (`MacSidebarCapture+*.swift`).
struct MacSidebarCapture: Sendable {
    let registryID: String
    let workspaces: String
    let personalRows: String
    let personalGroups: String
    let documentItems: String
    let layoutPins: String
}

struct MacSidebarRow: Equatable, CustomStringConvertible {
    var key: String
    var group: String?
    var description: String { group.map { "\(key)@\($0)" } ?? key }
}

/// `MacSidebarCapture`'s lines as the replies the phone reads, and both sides' orders.
struct MacSidebarReplies {
    let capture: MacSidebarCapture
    let listed: [(key: String, resource: String, pinned: Bool)]

    init(_ capture: MacSidebarCapture) {
        self.capture = capture
        listed = Self.lines(capture.workspaces).map { ($0[0], $0[1], $0[2] == "1") }
    }

    private static func lines(_ text: String) -> [[String]] {
        text.split(separator: "\n").map { $0.split(separator: " ").map(String.init) }
    }

    private static func optional(_ field: String) -> String? { field == "-" ? nil : field }

    private static func reply(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    var personal: Data {
        let rows: [[String: Any]] = Self.lines(capture.personalRows).map { f in
            ["session_id": f[0], "workspace_key": f[1], "index": Int(f[2]) ?? 0, "group": Self.optional(f[3]).map { $0 as Any } ?? NSNull()]
        }
        let groups: [[String: Any]] = Self.lines(capture.personalGroups).map { f in
            ["id": f[0], "name": "", "index": Int(f[1]) ?? 0, "top_index": Self.optional(f[2]).flatMap { Int($0) }.map { $0 as Any } ?? NSNull(),
             "collapsed": f[3] == "1", "color": f[4], "profile": "default", "pinned": false]
        }
        return Self.reply(["ok": true, "data": ["workspaces": rows, "groups": groups, "pins": [], "profiles": []]])
    }

    var layout: Data {
        let items: [[String: Any]] = Self.lines(capture.layoutPins).map { f in
            ["id": f[0], "ref": ["kind": "workspace", "value": f[1]]]
        }
        return Self.reply(["ok": true, "result": ["revision": "1", "sections": [["id": "sec_pinned", "items": items]]]])
    }

    var document: Data {
        let items: [[String: Any]] = Self.lines(capture.documentItems).map { f in
            var item: [String: Any] = ["id": f[1], "section": f[2], "order": f[3]]
            if let parent = Self.optional(f[4]) { item["parent"] = parent }
            item["body"] = f[0] == "w"
                ? ["type": "workspace", "ref": ["session_id": f[5], "workspace_id": f[6]]]
                : ["type": "group", "name": "", "collapsed": f[5] == "1", "color": f[6], "profile": "default"]
            return item
        }
        return Self.reply(["ok": true, "result": ["revision": "1", "sections": [], "items": items]])
    }

    /// The phone's Pinned (by pin place) and Workspaces rows (by sidebar place), as the Workspaces
    /// inbox orders one Mac's rows.
    func phoneOrder(_ arrangement: SidebarArrangement) -> (pinned: [String], rows: [MacSidebarRow]) {
        var list = listed.map { entry in
            var ws = Workspace(id: entry.key, macID: "mac", title: entry.key, directory: "~", tabs: [],
                               lastActivityAt: Date(timeIntervalSince1970: 0))
            ws.resourceID = entry.resource
            return ws
        }
        arrangement.apply(to: &list, registryID: capture.registryID,
                          legacyPinned: Set(listed.filter(\.pinned).map(\.key)))
        let daemon = Dictionary(uniqueKeysWithValues: listed.enumerated().map { ($1.key, $0) })
        let pinned = list.filter(\.isPinned)
            .sorted { ($0.pinIndex ?? .max, daemon[$0.id] ?? 0) < ($1.pinIndex ?? .max, daemon[$1.id] ?? 0) }
        let rows = list.filter { !$0.isPinned }
            .sorted { ($0.sidebarIndex ?? .max, daemon[$0.id] ?? 0) < ($1.sidebarIndex ?? .max, daemon[$1.id] ?? 0) }
        return (pinned.map(\.id), rows.map { MacSidebarRow(key: $0.id, group: $0.group?.id) })
    }

    /// The Mac sidebar's Pinned section and this Mac's section, straight off the document: items by
    /// order key (byte order), a group's members by their own order at the group's place.
    func macOrder() -> (pinned: [String], rows: [MacSidebarRow]) {
        let key = Dictionary(uniqueKeysWithValues: listed.map { ($0.resource, $0.key) })
        let items = Self.lines(capture.documentItems)
        func byOrder(_ a: [String], _ b: [String]) -> Bool { a[3].utf8.lexicographicallyPrecedes(b[3].utf8) }
        // The Pinned band's top-level workspaces (a pinned group's members are not pinned: pinning rule 6).
        let pinned = items.filter { $0[0] == "w" && $0[2] == "sec_pinned" && $0[4] == "-" }.sorted(by: byOrder).compactMap { key[$0[6]] }
        let section = "sec_m_\(capture.registryID)"
        var rows: [MacSidebarRow] = []
        for item in items.filter({ $0[2] == section && $0[4] == "-" }).sorted(by: byOrder) {
            if item[0] == "w" {
                if let k = key[item[6]] { rows.append(MacSidebarRow(key: k)) }
                continue
            }
            let group = item[1].hasPrefix("itm_g_") ? String(item[1].dropFirst("itm_g_".count)) : item[1]
            for member in items.filter({ $0[0] == "w" && $0[4] == item[1] }).sorted(by: byOrder) {
                if let k = key[member[6]] { rows.append(MacSidebarRow(key: k, group: group)) }
            }
        }
        return (pinned, rows)
    }
}
