import Foundation
import Testing
@testable import CmuxMobileLive

/// The Mac's phone host trims the phone's own `list-workspaces` answers (cmux-mobile-host
/// `workspaces_trim.rs`): every `null` member of `data.workspaces` is dropped, and the `false`
/// of the members in `falseMeansAbsent`. On a Mac with 291 workspaces and 872 tabs that took the
/// answer from 1.23 MB to 0.65 MB, so a relayed link carries it inside the phone's deadline.
/// The phone must read the trimmed answer exactly as it reads the whole one: this suite parses
/// both and compares everything `DaemonTree` derives.
@Suite struct TrimmedWorkspaceListTests {
    /// The host's list (`FALSE_MEANS_ABSENT`): each is read only as `as? Bool == true` or
    /// `!= true`. A tab's `pinned` is not one (`DaemonTree` tells its `false` from absent).
    static let falseMeansAbsent: Set<String> = [
        "active", "browser_frames_stalled", "dead", "git_detached", "keep_awake", "marked_unread",
        "recovered", "supports_clear_history_key_fallback",
    ]

    /// The host's rule, applied to a decoded answer.
    static func trim(_ value: Any) -> Any {
        if let object = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (key, member) in object {
                if member is NSNull { continue }
                if let flag = member as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(), !flag.boolValue,
                   falseMeansAbsent.contains(key) { continue }
                out[key] = trim(member)
            }
            return out
        }
        if let items = value as? [Any] { return items.map(trim) }
        return value
    }

    static func trimmed(_ reply: Data) throws -> Data {
        var object = try #require(try JSONSerialization.jsonObject(with: reply) as? [String: Any])
        var data = try #require(object["data"] as? [String: Any])
        data["workspaces"] = trim(data["workspaces"] as Any)
        object["data"] = data
        return try JSONSerialization.data(withJSONObject: object)
    }

    /// Every shape the daemon writes that the phone reads: a live and an ended shell, a browser,
    /// an agent chat tab, pinned and unpinned tabs and workspaces, a dead pane, a split layout,
    /// an inactive screen, tab groups, a notification and an unread mark.
    static let reply = Data("""
    {"ok":true,"id":7,"data":{"workspace_revision":12,"pane_revision":4,"registry_id":"reg-1","generation":3,"groups":[],
     "workspaces":[
      {"id":1,"key":"ws-a","name":"api","kind":"normal","active":true,"pinned":true,"keep_awake":false,
       "marked_unread":false,"recovered":false,"unread_count":0,"color":null,"name_source":"user","screens":[
        {"id":1,"active":true,"active_pane":1,"pinned":false,"zoomed_pane":null,"name":null,
         "layout":{"type":"split","split":7,"dir":"horizontal","ratio":0.4,
                   "a":{"type":"leaf","pane":1},"b":{"type":"leaf","pane":2}},
         "panes":[
          {"id":1,"active_tab":1,"dead":false,"focused_at":null,"resource_id":"res_pane_1",
           "tab_groups":[{"id":"g1","name":"build","color":null,"icon":null,"saved_id":null,"collapsed":false}],
           "tabs":[
            {"surface":11,"kind":"pty","title":"zsh","title_text":"zsh","cwd":"/Users/me/api","dead":false,
             "pinned":false,"group":"g1","git_branch":null,"git_detached":false,"url":null,"favicon_url":null,
             "browser_engine":null,"browser_profile_id":null,"browser_frames_stalled":null,"conversation":null,
             "notification":{"notification":5,"unread":true,"created_at_ms":1796000000000},
             "supports_clear_history_key_fallback":false,"terminal_id":"term_11","terminal_incarnation":"inc_11",
             "terminal_resource_id":"res_term_11","terminal_state":"running","tab_resource_id":"res_tab_11",
             "name":null,"program_status":null,"attention":null,"relaunch":null,"end":null,"short_id":"s11",
             "size":{"cols":100,"rows":30}},
            {"surface":12,"kind":"pty","title":"done","cwd":null,"dead":true,"pinned":true,"group":null,
             "git_detached":false,"notification":null,"terminal_id":"term_12","terminal_incarnation":"inc_12",
             "terminal_resource_id":"res_term_12","terminal_state":"exited","tab_resource_id":"res_tab_12",
             "name":"my shell","end":{"code":0}}
           ]},
          {"id":2,"active_tab":0,"dead":false,"tab_groups":[],"resource_id":"res_pane_2","tabs":[
            {"surface":13,"kind":"browser","title":"Docs","url":"https://example.com/docs","pinned":false,
             "favicon_url":"https://example.com/favicon.ico","browser_engine":"cef","browser_profile_id":null,
             "browser_frames_stalled":false,"browser_renderer":"cef","cwd":null,"dead":false,"git_detached":false,
             "terminal_id":null,"terminal_incarnation":null,"terminal_resource_id":null,"terminal_state":null,
             "tab_resource_id":"res_tab_13","notification":null,"conversation":null}
          ]}
         ]},
        {"id":2,"active":false,"active_pane":3,"pinned":false,"zoomed_pane":null,"layout":{"type":"leaf","pane":3},
         "panes":[{"id":3,"active_tab":0,"dead":true,"tab_groups":[],"tabs":[
            {"surface":14,"kind":"pty","title":"old","cwd":"/tmp","dead":true,"pinned":false,"git_detached":false}
         ]}]}
       ]},
      {"id":2,"key":"ws-b","name":"chat","kind":"normal","active":false,"pinned":false,"keep_awake":false,
       "marked_unread":true,"recovered":false,"unread_count":0,"screens":[
        {"id":3,"active":true,"active_pane":4,"pinned":false,"layout":{"type":"leaf","pane":4},
         "panes":[{"id":4,"active_tab":0,"dead":false,"tab_groups":[],"tabs":[
            {"surface":15,"kind":"conversation","title":"Agent","pinned":false,"dead":false,"cwd":null,
             "conversation":{"page":"chat","agent_session":{"session":"sess-1","harness":"claude","host":null}},
             "notification":null,"git_detached":false,"tab_resource_id":"res_tab_15"}
         ]}]}
       ]}
     ]}}
    """.utf8)

    @Test func theTrimmedAnswerReadsLikeTheWholeOne() throws {
        let now = Date(timeIntervalSince1970: 1_796_000_100)
        let trimmed = try Self.trimmed(Self.reply)
        #expect(trimmed.count < Self.reply.count)
        let whole = try DaemonTree(reply: Self.reply, macID: "mac", now: now)
        let small = try DaemonTree(reply: trimmed, macID: "mac", now: now)
        #expect(small.workspaces == whole.workspaces)
        #expect(small.homeWorkspaces == whole.homeWorkspaces)
        #expect(small.agentTabs == whole.agentTabs)
        #expect(small.surfaces == whole.surfaces)
        #expect(small.directories == whole.directories)
        #expect(small.panes == whole.panes)
        #expect(small.tabPlaces == whole.tabPlaces)
        #expect(small.terminals == whole.terminals)
        #expect(small.workspaceNumbers == whole.workspaceNumbers)
        #expect(small.groupPanes == whole.groupPanes)
        #expect(small.paneSlots == whole.paneSlots)
        #expect(small.chatDockPanes == whole.chatDockPanes)
        #expect(small.revision == whole.revision)
        #expect(small.registryID == whole.registryID)
        #expect(small.legacyPinned == whole.legacyPinned)
        #expect(small.notificationMarkers.keys.sorted() == whole.notificationMarkers.keys.sorted())
        // The fixture exercises what the trim touches: something was read from it.
        #expect(whole.workspaces.count == 2)
        #expect(whole.legacyPinned == ["ws-a"])
        #expect(!whole.surfaces.isEmpty && !whole.directories.isEmpty)
    }

    @Test func aTabsPinnedFalseIsNeverTrimmed() throws {
        let trimmed = try Self.trimmed(Self.reply)
        let object = try #require(try JSONSerialization.jsonObject(with: trimmed) as? [String: Any])
        let data = try #require(object["data"] as? [String: Any])
        let workspaces = try #require(data["workspaces"] as? [[String: Any]])
        let screens = try #require(workspaces[0]["screens"] as? [[String: Any]])
        let panes = try #require(screens[0]["panes"] as? [[String: Any]])
        let tabs = try #require(panes[0]["tabs"] as? [[String: Any]])
        #expect(tabs[0]["pinned"] as? Bool == false)
        #expect(tabs[0]["dead"] == nil && tabs[0]["git_branch"] == nil)
    }
}
