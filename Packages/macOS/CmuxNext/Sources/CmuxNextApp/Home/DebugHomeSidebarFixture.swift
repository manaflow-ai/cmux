#if DEBUG || CMUX_BENCH_HOOKS
import CmuxHomeCore
import CmuxNextChiefPetWiring
import CmuxNextHome
import CmuxNextHomeModel
import CmuxNextSettings
import Foundation

/// DEBUG ONLY. `debug.home.sidebar_fixture` {count (default 5, at most 12),
/// pinned (default 3)}: lists that many fixture conversations in the active
/// window's Home sidebar (the sidebar only, never the store or the owner),
/// the first `pinned` of them pinned, so a pin drag can be proven on a test
/// window that has only its Chief. `count: 0` removes them.
/// `chiefs` [{id, name, mascot?}] lists one Chief DM each after them (`channels` [title]: one channel each), each Chief wearing the
/// character `mascot` picks for it (``ChiefMascotPicks``; none: its own or the default).
/// `team` (at most 12) lists that many fixture team members with no DM after the conversations
/// (`team: 0` removes them). `width`, `select` (an unpinned row's index), `select_pinned` (a pinned one's), `search`, `query`, `unread`, `filter_look` (`HomeFilterLook`) set the list's look (`HomeSidebarView.debugLook`),
/// after the rows (no `count` keeps them); the answer carries the header's frames. `edge_text: true`: long names, previews, emoji, unread. `messages` [{row, text}]: ``HomeSidebarFixtureRows/messageHits(_:in:now:)``.
/// `new_message` (a team size) opens New Message and fills its list with fixture Chiefs and teammates;
/// `intro` ("welcome" | "askFocus") shows that intro on the shown Chief (neither touches other rows). `chatList` shows or folds the list (Chats).
/// `hover_draft: true` moves the synthesized pointer (`DebugHover`) onto the New Message row, so
/// its x shows (captures of the row's hover).
@MainActor
enum DebugHomeSidebarFixture {
    static func page(_ services: AppServices) -> TopHomePageView? { let pages = [HomeDockTab.view(services)?.messages, services.windows.active?.topPages.views[.home] as? TopHomePageView].compactMap { $0 }; return pages.first { $0.window != nil && $0.window == services.windows.active?.window && !$0.isHiddenOrHasHiddenAncestor } ?? pages.first } // the Home page on screen: docked Home or classic Home (both can exist; a hidden one shares the rows)
    static func handle(_ params: [String: JSONValue], services: AppServices) -> JSONValue {
        guard let page = Self.page(services) else {
            return .object(["error": .string("no Home page in the active window")])
        }
        if let raw = params["intro"]?.stringValue, let kind = ChiefIntroKind(rawValue: raw) { page.host?.transcript.showFirstRunIntro(kind) }
        if let size = params["new_message"]?.intValue {
            if !page.isComposingNewMessage { page.presentNewMessage() }
            page.newMessage?.field.debugFillFixture(team: Array(HomeSidebarFixtureRows.names.prefix(max(0, size))))
            return .object(["rows": .number(Double(page.newMessage?.field.suggestions.rows.count ?? -1))])
        }
        if params["hover_draft"]?.boolValue == true, let window = page.window, let point = page.list.draftRowCenterInWindow {
            return .object(["owners": .number(Double(DebugHover.move(to: point, in: window)))])
        }
        if params["intro"] != nil { return .object(["intro": .bool(page.host != nil)]) }
        if let shown = params["chatList"]?.boolValue { page.split.showsList = shown; return .object(["chatList": .bool(page.split.showsList)]) }
        if ["width", "select", "select_pinned", "search", "unread", "filter_look"].contains(where: { params[$0] != nil }) { page.split.showsList = true }
        if let team = params["team"]?.intValue {
            page.sidebar.debugTeam = HomeSidebarFixtureRows.team(team)
            page.list.update(page.sidebar.model())
        }
        if let messages = params["messages"]?.arrayValue { page.list.messageSearch.debugHits = HomeSidebarFixtureRows.messageHits(messages.map { ($0["row"]?.intValue, $0["text"]?.stringValue) }, in: page.sidebar.debugRows, now: Date()) }
        if params["count"] != nil || params["chiefs"] != nil || params["channels"] != nil || !["width", "select", "select_pinned", "search", "unread", "team", "filter_look", "messages", "query"].contains(where: { params[$0] != nil }) {
            let count = min(HomeSidebarFixtureRows.names.count, max(0, params["count"]?.intValue ?? 5)), pinned = min(count, max(0, params["pinned"]?.intValue ?? 3))
            let chiefs = (params["chiefs"]?.arrayValue ?? []).compactMap { entry -> (id: String, name: String)? in
                guard let id = entry["id"]?.stringValue, let name = entry["name"]?.stringValue else { return nil }
                if let mascot = entry["mascot"]?.stringValue { services.chiefMascotPicks.remember(mascot, for: id) }
                return (id, name)
            }
            services.home.debugChiefs = Set(chiefs.map(\.id))
            let fixture = HomeSidebarFixtureRows(me: services.home.homeStore.me, now: Date())
            page.sidebar.debugRows = fixture.rows(count: count, edgeText: params["edge_text"]?.boolValue == true) + fixture.chiefRows(chiefs) + fixture.channelRows((params["channels"]?.arrayValue ?? []).compactMap(\.stringValue))
            for row in page.sidebar.debugRows.prefix(pinned) where !page.sidebar.pins.isPinned(row) { page.sidebar.setPinned(true, row.id) }
            page.list.update(page.sidebar.model())
        }
        guard let look = page.list.debugLook(width: params["width"]?.doubleValue, select: params["select"]?.intValue, unread: params["unread"]?.boolValue, search: params["search"]?.boolValue, query: params["query"]?.stringValue, filterLook: params["filter_look"]?.intValue, selectPinned: params["select_pinned"]?.intValue) else { return .object(["error": .string("no such row")]) }
        return JSONValue(foundation: look.merging(["rows": page.sidebar.debugRows.map(\.id.rawValue)]) { a, _ in a }) ?? .null
    }
}
#endif
