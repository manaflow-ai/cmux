import Foundation
import Testing
import CmuxMobileModel
@testable import CmuxMobileLive

/// `list-workspaces-omit-empty-v1`: a row without its null, false, [] and {} fields reads as the
/// same workspaces, tabs and tree maps as the whole row, for every tab kind the phone shows.
@Suite struct DaemonTreeOmitEmptyTests {
    /// The daemon's `tree_json::omit_empty_fields`: each field of a workspace, its screens, panes
    /// and tabs whose value is null, false, [] or {}, except `screens`, `panes` and `tabs`.
    static func omitEmpty(_ reply: [String: Any]) -> [String: Any] {
        func strip(_ object: [String: Any]) -> [String: Any] {
            object.filter { key, value in
                if ["screens", "panes", "tabs"].contains(key) { return true }
                switch value {
                case is NSNull: return false
                // Built here from Swift values: a Bool is a Bool, never an Int (`active_tab: 0` stays).
                case let flag as Bool where type(of: value) == Bool.self: return flag
                case let items as [Any]: return !items.isEmpty
                case let fields as [String: Any]: return !fields.isEmpty
                default: return true
                }
            }
        }
        func children(_ object: inout [String: Any], _ key: String, _ each: ([String: Any]) -> [String: Any]) {
            guard let items = object[key] as? [[String: Any]] else { return }
            object[key] = items.map(each)
        }
        var data = reply["data"] as! [String: Any]
        data["workspaces"] = (data["workspaces"] as! [[String: Any]]).map { workspace in
            var workspace = strip(workspace)
            children(&workspace, "screens") { screen in
                var screen = strip(screen)
                children(&screen, "panes") { pane in
                    var pane = strip(pane)
                    children(&pane, "tabs", strip)
                    return pane
                }
                return screen
            }
            return workspace
        }
        return ["id": reply["id"] as Any, "ok": true, "data": data]
    }

    /// The daemon's `tree_json::slim_fields` then `omit_empty_fields`: only the fields the phone reads.
    static func slim(_ reply: [String: Any]) -> [String: Any] {
        let workspaceFields: Set = ["id", "key", "resource_id", "name", "title", "color", "icon", "group", "pinned",
                                    "unread_count", "marked_unread", "kind", "screens"]
        let screenFields: Set = ["id", "name", "active", "active_pane", "zoomed_pane", "layout", "columns", "panes"]
        let paneFields: Set = ["id", "resource_id", "name", "dead", "active_tab", "focused_at", "tab_groups", "tabs"]
        let tabFields: Set = ["surface", "kind", "short_id", "name", "title", "dead", "relaunch", "pinned", "group", "cwd",
                              "git_branch", "url", "conversation", "notification", "tab_resource_id", "content_resource_id",
                              "terminal_id", "terminal_incarnation", "terminal_resource_id"]
        var data = reply["data"] as! [String: Any]
        data["workspaces"] = (data["workspaces"] as! [[String: Any]]).map { workspace in
            var workspace = workspace.filter { workspaceFields.contains($0.key) }
            workspace["screens"] = (workspace["screens"] as? [[String: Any]])?.map { screen in
                var screen = screen.filter { screenFields.contains($0.key) }
                screen["panes"] = (screen["panes"] as? [[String: Any]])?.map { pane in
                    var pane = pane.filter { paneFields.contains($0.key) }
                    pane["tabs"] = (pane["tabs"] as? [[String: Any]])?.map { $0.filter { tabFields.contains($0.key) } }
                    return pane
                }
                return screen
            }
            return workspace
        }
        return omitEmpty(["id": reply["id"] as Any, "ok": true, "data": data])
    }

    static func tab(_ surface: Int, kind: String, _ fields: [String: Any] = [:]) -> [String: Any] {
        var tab: [String: Any] = [
            "surface": surface, "kind": kind, "short_id": "00\(surface)", "tab_resource_id": "tab_\(surface)",
            "title": NSNull(), "name": NSNull(), "cwd": NSNull(), "git_branch": NSNull(), "git_detached": false,
            "dead": false, "pinned": false, "group": NSNull(), "notification": NSNull(), "relaunch": NSNull(),
            "conversation": NSNull(), "url": NSNull(), "terminal_id": NSNull(), "terminal_incarnation": NSNull(),
            "terminal_resource_id": NSNull(), "browser_engine": NSNull(), "browser_error": NSNull(),
            "browser_frames_stalled": false, "attention": NSNull(), "size": ["cols": 80, "rows": 24],
            "title_text": "", "program_status": NSNull(), "terminal_state": ["phase": "running"], "host_record_version": 3,
        ]
        for (key, value) in fields { tab[key] = value }
        return tab
    }

    /// A Mac with each tab kind: a terminal in a git checkout, an ended shell, a parked one, a
    /// browser, an agent chat, a phone page, a pinned grouped tab with a retained notification;
    /// an empty workspace, a home, a pinned colored one with a split layout.
    static var reply: [String: Any] {
        let terminal = tab(10, kind: "pty", ["title": "zsh", "cwd": "/Users/me/work/app", "git_branch": "main",
                                             "terminal_id": "t-10", "terminal_incarnation": "i1", "terminal_resource_id": "term_10"])
        let ended = tab(11, kind: "pty", ["dead": true, "terminal_id": "t-11", "cwd": "/tmp"])
        let parked = tab(12, kind: "pty", ["dead": true, "terminal_id": "t-12", "relaunch": ["on_show": true]])
        let browser = tab(13, kind: "browser", ["url": "https://example.com/a", "title": "Example", "browser_engine": "cef",
                                                "content_resource_id": "browser_13"])
        let chat = tab(14, kind: "conversation", ["title": "about:blank", "conversation": [
            "agent_session": ["session": "s-1", "harness": "claude", "host": NSNull()], "page": NSNull()]])
        let phone = tab(15, kind: "conversation", ["conversation": ["page": "phone"]])
        let grouped = tab(16, kind: "pty", ["pinned": true, "group": "g1", "name": "Server", "terminal_id": "t-16",
                                            "notification": ["notification": 7, "unread": true, "created_at_ms": 1_700_000_000_000]])
        func pane(_ id: Int, _ tabs: [[String: Any]], active: Int, groups: [[String: Any]] = []) -> [String: Any] {
            ["id": id, "resource_id": "pane_\(id)", "name": NSNull(), "dead": false, "active_tab": active,
             "focused_at": id, "tab_groups": groups, "tabs": tabs]
        }
        let split: [String: Any] = ["type": "split", "split": 9, "dir": "horizontal", "ratio": 0.5,
                                    "a": ["type": "leaf", "pane": 2], "b": ["type": "leaf", "pane": 3]]
        let workspaces: [[String: Any]] = [
            ["id": 1, "key": "ws-1", "resource_id": "ws_1", "name": "app", "title": NSNull(), "pinned": true,
             "color": "#ff0000", "icon": NSNull(), "group": NSNull(), "marked_unread": false, "unread_count": 2,
             "kind": "normal", "app": NSNull(), "recovered": false, "keep_awake": false, "active": true, "screen_groups": [],
             "short_id": "0001", "name_source": "user", "name_revision": "3",
             "screens": [["id": 5, "active": true, "active_pane": 2, "name": NSNull(), "zoomed_pane": NSNull(),
                          "layout": split, "columns": [], "panes": [
                              pane(2, [terminal, ended, parked], active: 0),
                              pane(3, [browser, chat, phone, grouped], active: 1,
                                   groups: [["id": "g1", "name": "API", "color": "blue", "saved_id": NSNull(), "collapsed": false]]),
                          ]]]],
            ["id": 20, "key": "ws-20", "resource_id": "ws_20", "name": "workspace-3", "title": NSNull(), "pinned": false,
             "color": NSNull(), "icon": NSNull(), "group": NSNull(), "marked_unread": true, "unread_count": 0,
             "kind": "normal", "active": false, "screen_groups": [],
             "screens": [["id": 21, "active": true, "active_pane": 22, "layout": ["type": "leaf", "pane": 22],
                          "panes": [pane(22, [tab(23, kind: "conversation", ["conversation": [
                              "agent_session": ["session": "s-2", "harness": "codex"]]])], active: 0)]]]],
            ["id": 30, "key": "ws-30", "resource_id": "ws_30", "name": NSNull(), "title": "", "pinned": false,
             "kind": "normal", "active": false, "screen_groups": [], "screens": []],
            ["id": 40, "key": "home", "resource_id": "ws_40", "name": "Home", "kind": "home", "pinned": false,
             "screens": [["id": 41, "active": true, "active_pane": 42, "panes": [pane(42, [tab(43, kind: "pty")], active: 0)]]]],
        ]
        return ["id": "m1", "ok": true, "data": ["workspace_revision": 4, "registry_id": "r", "workspaces": workspaces]]
    }

    static func tree(_ reply: [String: Any]) throws -> DaemonTree {
        let agents = AgentStates()
        return try DaemonTree(reply: JSONSerialization.data(withJSONObject: reply), macID: "mac", agents: agents,
                              now: Date(timeIntervalSince1970: 1_800_000_000))
    }

    @Test(arguments: ["omit-empty", "slim"])
    func aSmallerRowReadsAsTheWholeRow(_ shape: String) throws {
        let full = try Self.tree(Self.reply)
        let slimReply = shape == "slim" ? Self.slim(Self.reply) : Self.omitEmpty(Self.reply)
        let slim = try Self.tree(slimReply)
        // Something was left out, or this proves nothing.
        let fullBytes = try JSONSerialization.data(withJSONObject: Self.reply).count
        let slimBytes = try JSONSerialization.data(withJSONObject: slimReply).count
        let omitBytes = try JSONSerialization.data(withJSONObject: Self.omitEmpty(Self.reply)).count
        #expect(slimBytes * 10 < fullBytes * 8, "\(slimBytes) of \(fullBytes)")
        if shape == "slim" { #expect(slimBytes < omitBytes, "\(slimBytes) slim, \(omitBytes) omit-empty") }
        #expect(slim.workspaces == full.workspaces)
        #expect(slim.homeWorkspaces == full.homeWorkspaces)
        #expect(slim.agentTabs == full.agentTabs)
        #expect(slim.surfaces == full.surfaces)
        #expect(slim.directories == full.directories)
        #expect(slim.panes == full.panes)
        #expect(slim.tabPlaces == full.tabPlaces)
        #expect(slim.terminals == full.terminals)
        #expect(slim.workspaceNumbers == full.workspaceNumbers)
        #expect(slim.groupPanes == full.groupPanes)
        #expect(slim.paneSlots == full.paneSlots)
        #expect(slim.chatDockPanes == full.chatDockPanes)
        #expect(slim.legacyPinned == full.legacyPinned)
        #expect(slim.notificationMarkers == full.notificationMarkers)
        // Every kind is in the model, so each was compared.
        let kinds = Set(full.workspaces.flatMap(\.tabs).map(\.kind))
        #expect(kinds == [.terminal, .browser, .agent, .simulator])
        #expect(full.workspaces.flatMap(\.tabs).contains { $0.shellEnded == true })
        #expect(full.workspaces.first?.branch == "main")
    }
}
