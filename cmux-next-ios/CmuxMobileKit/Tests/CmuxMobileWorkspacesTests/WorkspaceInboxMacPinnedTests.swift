import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// The Workspaces list's Pinned section is the Mac's Pinned section: the workspaces at the top level of
/// its Pinned band, in their order. A member pinned inside its group stays in its group with its mark;
/// a pinned group's members list under their group, never in Pinned.
@Suite struct WorkspaceInboxMacPinnedTests {
    let macs = [MacDevice(id: "mac", name: "Studio", isOnline: true)]

    /// The Mac's sidebar document: band rows App Store and Browser, a pinned group (Launch) whose member
    /// keys sort before the band's, Gmail pinned in Feedback and Composer pinned in iOS.
    static func document(gmailPinned: Bool = true) -> [String: Any] {
        func ws(_ id: String, _ section: String, _ order: String, parent: String? = nil, pinned: Bool = false) -> [String: Any] {
            var item: [String: Any] = ["id": "itm_\(id)", "section": section, "order": order,
                                       "body": ["type": "workspace", "ref": ["session_id": "r", "workspace_id": id]]]
            if let parent { item["parent"] = parent }
            if pinned { item["extra"] = ["pinned": true] }
            return item
        }
        func group(_ id: String, _ section: String, _ order: String) -> [String: Any] {
            ["id": "itm_g_\(id)", "section": section, "order": order, "body": ["type": "group", "name": id, "collapsed": false]]
        }
        let items: [[String: Any]] = [
            ws("appstore", "sec_pinned", "WW"), ws("browser", "sec_pinned", "X"),
            group("launch", "sec_pinned", "e"),
            ws("speed", "sec_pinned", "G", parent: "itm_g_launch"), ws("heat", "sec_pinned", "H", parent: "itm_g_launch"),
            ws("loose", "sec_m_r", "L"),
            group("feedback", "sec_m_r", "M"),
            ws("gmail", "sec_m_r", "V", parent: "itm_g_feedback", pinned: gmailPinned),
            ws("other", "sec_m_r", "W", parent: "itm_g_feedback"),
            group("ios", "sec_m_r", "N"),
            ws("tail", "sec_m_r", "0", parent: "itm_g_ios"),
            ws("composer", "sec_m_r", "1l", parent: "itm_g_ios", pinned: true),
        ]
        return ["revision": "1", "sections": [["id": "sec_pinned"], ["id": "sec_m_r"]], "items": items]
    }

    func inbox(_ doc: [String: Any] = Self.document(), edit: (inout [Workspace]) -> Void = { _ in }) throws -> WorkspaceInbox {
        let parsed = try #require(SidebarArrangement.document(doc))
        var list = ["appstore", "browser", "speed", "heat", "loose", "gmail", "other", "tail", "composer"].map { id in
            var ws = Workspace(id: id, macID: "mac", title: id, directory: "~", tabs: [], lastActivityAt: Date(timeIntervalSince1970: 0))
            ws.resourceID = id
            return ws
        }
        _ = SidebarArrangement(rows: [], pins: parsed.pins, documentItems: parsed.items, documentRows: parsed.rows,
                               documentGroups: parsed.groups).apply(to: &list, registryID: "r", legacyPinned: [])
        edit(&list)
        return WorkspaceInbox(scope: .all, macs: macs, workspaces: list)
    }

    @Test func pinnedIsTheMacsPinnedSectionInItsOrder() throws {
        let inbox = try inbox()
        #expect(inbox.pinned.map(\.id) == ["appstore", "browser"])
        #expect(inbox.recent.map(\.id) == ["speed", "heat", "loose", "gmail", "other", "tail", "composer"])
        #expect(inbox.recent.first { $0.id == "speed" }?.group?.id == "launch")
        let gmail = try #require(inbox.recent.first { $0.id == "gmail" })
        #expect(gmail.isPinnedInGroup && gmail.group?.id == "feedback")
    }

    @Test func unpinInsideAGroupOnTheMacOnlyClearsTheMark() throws {
        let inbox = try inbox(Self.document(gmailPinned: false))
        #expect(inbox.pinned.map(\.id) == ["appstore", "browser"])
        #expect(inbox.recent.first { $0.id == "gmail" }?.isPinnedInGroup == false)
    }

    /// Pin from the phone marks a grouped row pinned in its group at once (before the Mac's echo): it
    /// stays in its group and never shows in Pinned.
    @Test func aPhonePinInAGroupStaysInItsGroup() throws {
        let inbox = try inbox { list in
            if let i = list.firstIndex(where: { $0.id == "other" }) { list[i].isPinnedInGroup = true }
        }
        #expect(inbox.pinned.map(\.id) == ["appstore", "browser"])
        #expect(inbox.recent.first { $0.id == "other" }?.group?.id == "feedback")
    }

    /// Move Up / Down moves a band tile among the band's tiles only.
    @Test func bandMovesStayInTheBand() throws {
        let inbox = try inbox()
        let row = { (id: String) in try #require(inbox.pinned.first { $0.id == id }) }
        #expect(inbox.macOrder(of: try row("appstore")).map(\.id) == ["appstore", "browser"])
        #expect(inbox.moves(of: try row("browser")) == (true, false))
    }
}
