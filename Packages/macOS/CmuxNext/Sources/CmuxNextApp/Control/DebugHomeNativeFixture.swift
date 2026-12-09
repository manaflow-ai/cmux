#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
import CmuxNextDesign
import CmuxNextHome
import CmuxNextHomeEngine
import CmuxNextHomeModel
import CmuxNextSettings

/// DEBUG ONLY: `debug.home_native_fixture.open` opens the native Home
/// transcript (`HomeNativeTranscriptView`) over the mock owner's fixture
/// data as an internal page tab of the active window, for screenshots
/// (`debug.window_snapshot`) and dogfood before the real Home wiring.
/// Compiled out of Release with this whole file.
nonisolated extension InternalPageID {
    static let homeNativeFixture = InternalPageID(rawValue: "home-native-fixture")
}

@MainActor
final class DebugHomeNativeFixture: InternalPageProvider {
    private var fixtures: [String: HomeNativeFixture] = [:]
    /// The app's made-ahead file picker, for each fixture's "+".
    private let openPanel: MadeAheadOpenPanel
    private weak var homes: HomeChiefHomes? // registers each shown transcript's Start now row (startsOwnAgents)

    init(openPanel: MadeAheadOpenPanel, homes: HomeChiefHomes?) { (self.openPanel, self.homes) = (openPanel, homes) }
    /// The open fixture whose transcript is `view`.
    func fixture(showing view: HomeNativeTranscriptView) -> HomeNativeFixture? { fixtures.values.first { $0.shows(view) } }
    /// The next page shows the attachment fixture (`{"attachments": true}`), under the chat column's compose button (`{"compose": true}`).
    var next = (attachments: false, compose: false)

    var page: InternalPageID { .homeNativeFixture }
    var title: String { HomeNativeFixture.title }
    var symbol: String { "bubble.left.and.bubble.right" }

    func makeView(for key: String, in window: WindowController?) -> NSView {
        let fixture = HomeNativeFixture(attachments: next.attachments, openPanel: openPanel, compose: next.compose)
        next = (false, false)
        fixture.onShow = { [weak homes = self.homes] in homes?.startsOwnAgents($0) }
        fixtures[key] = fixture
        return fixture.container
    }

    func tabClosed(_ key: String) {
        fixtures.removeValue(forKey: key)?.close()
    }

    /// `debug.home.attach`: the shown Home composer of the active window
    /// (the real Home tab or this fixture) takes the files by path.
    static func attach(_ params: [String: JSONValue], services: AppServices) -> JSONValue {
        let paths = params["paths"]?.arrayValue?.compactMap(\.stringValue) ?? params["path"]?.stringValue.map { [$0] } ?? []
        guard let via = HomeAttachVia(rawValue: params["via"]?.stringValue ?? "drop") else {
            return .object(["error": .string("via must be drop, paste or pick")])
        }
        guard let view = HomeNativeTranscriptView.shown(in: services.windows.active?.window) else {
            return .object(["error": .string("no Home conversation is shown")])
        }
        let result = view.attachFiles(paths: paths, via: via)
        return .object(["ok": .bool(result == .accepted), "result": .string(result.rawValue), "via": .string(via.rawValue)])
    }

    /// `debug.home.drive` {action: focus | type | send | tapback | video | scroll
    /// | chat_colors | menu | geometry | link | texts | typing | rows | seed | resize | nudge | list | presence | live | agent_messages (notes, open, group, step, pill) | faces | chief_name (close) | chief_tab (profile), text, steps, elapsed, dx, dy, trims, rows, mine, tab, prefix, limit}: drives the shown Home through its own entry points (the
    /// field's text system, Return's send, the tapback picker's react, the
    /// scroll view) for screenshots and recordings on a window that is
    /// never key. `tab` (a key from `debug.home` page.tabs) drives that Home tab.
    /// `seed` {rows: 50 | 500 | 5000}: FOR FILMS ONLY. Starts a fill of the shown transcript with generated rows and answers {started}; done when `debug.home` says shown_count == rows. The rows are ONLY in the store (the owner has none: a reconnect or a close + open reads the owner's tail again), and a send typed into a seeded Home collides with the seeded seqs.
    static func drive(_ params: [String: JSONValue], services: AppServices) -> JSONValue {
        if params["action"]?.stringValue == "list" { return DebugHome.driveDockList(params, services: services) }
        if params["action"]?.stringValue == "legacy_pins" { return DebugHome.legacyPins(params, services: services) }
        if params["action"]?.stringValue == "permalink" { return permalink(params, services: services) }
        let view: HomeNativeTranscriptView?
        if let tab = params["tab"]?.stringValue {
            view = (services.pages.provider(.homeTab) as? HomePageTab)?.tabs.first { $0.key == tab }?.view.host
                .flatMap(HomeNativeTranscriptView.first(in:))
        } else {
            // `window`: the Home view shown in that window (default: the active window's).
            let id = params["window"]?.stringValue, window = id.flatMap { services.windows.controller(for: $0)?.window }
            if let id, window == nil { return .object(["error": .string("no window \(id)")]) }
            view = HomeNativeTranscriptView.shown(in: window ?? services.windows.active?.window)
        }
        guard let view else { return .object(["error": .string("no Home conversation is shown")]) }
        let ok: Bool
        // The mock Home fixture showing `view` (nil for a real conversation): the fixture actions' one lookup.
        let shownFixture = (services.pages.provider(.homeNativeFixture) as? DebugHomeNativeFixture)?.fixture(showing: view)
        switch params["action"]?.stringValue ?? "" {
        case "chat_colors":
            // The shown view (the fixture too) follows the app's Chat Colors store; `home.chatColors` then sets them.
            // {sent, sentText, received, receivedText: "#RRGGBB" | "default", reset, panel}: the action's own store path.
            let store = services.home.chatColors, id = view.conversationID.rawValue
            view.chatColors = store
            let values = ["sent", "sentText", "received", "receivedText"].reduce(into: [String: String]()) { $0[$1] = params[$1]?.stringValue }
            do { try store.apply(values, reset: params["reset"]?.boolValue ?? false, to: id) } catch {
                return .object(["error": .string(error.localizedDescription)])
            }
            if params["panel"]?.boolValue == true { services.home.chatColorsPanel.show(conversation: id, name: "", over: view.window) }
            return .object(["ok": .bool(true), "conversation": .string(id), "colors": .string(store.colors(for: id).hexSummary)])
        case "menu": if let row = params["choose"]?.stringValue { return .object(["ok": .bool(view.debugChooseMenuItem(row, onBubble: params["text"]?.stringValue ?? ""))]) } // {choose, text}: that row of the bubble's menu
            let titles = view.debugMenuTitles(mine: params["mine"]?.boolValue ?? false) ?? []
            return .object(["ok": .bool(!titles.isEmpty), "items": .array(titles.map { .string($0) })])
        case "link":
            // A click on the first shown link with this prefix (a Chief subagent's `cmux://chief/`).
            let url = view.debugClickLink(prefix: params["prefix"]?.stringValue ?? "https://")
            return .object(["ok": .bool(url != nil), "url": url.map { .string($0) } ?? .null])
        case "fixture_approval":
            guard let fixture = shownFixture else { return .object(["error": .string("no mock Home fixture is shown")]) }
            return .object(["ok": .bool(fixture.debugApproval(result: params["result"]?.stringValue ?? "answered")),
                            "mock": .bool(true)])
        case "approval_state":
            guard let fixture = shownFixture else { return .object(["error": .string("no mock Home fixture is shown")]) }
            return JSONValue(foundation: fixture.debugApprovalState()) ?? .null
        case "fixture_typing":
            guard let fixture = shownFixture else { return .object(["error": .string("no mock Home fixture is shown")]) }
            return .object(["ok": .bool(fixture.debugTyping(params["on"]?.boolValue ?? true))])
        case "typing": return JSONValue(foundation: view.debugTypingState()) ?? .null
        case "rows": return JSONValue(foundation: view.debugRowsState()) ?? .null
        case "chief_intro": return JSONValue(foundation: view.debugChiefIntro(simulate: params["simulate"]?.stringValue, row: params["row"]?.stringValue, element: params["element"]?.stringValue)) ?? .null
        case "seed": return JSONValue(foundation: view.debugStartSeed(rows: params["rows"]?.intValue)) ?? .null
        case "resize":
            // Width changes in one main-thread turn (one display frame): the pass counters and rows after each.
            let trims = params["trims"]?.arrayValue?.compactMap(\.doubleValue) ?? []
            func rowsJSON() -> JSONValue {
                .array(view.debugRowFrames().map { r in
                    .object(["kind": .string(r.kind), "key": .string(r.key), "outgoing": .bool(r.outgoing),
                             "x": .number(Double(r.balloon.minX)), "maxX": .number(Double(r.balloon.maxX)),
                             "y": .number(Double(r.balloon.minY))])
                })
            }
            var steps: [JSONValue] = []
            for trim in trims {
                // The step's main-thread time (its width pass with the layout it causes), to tell a deferral the
                // frame budget asks for (a pass of 2 ms or more, e.g. a Debug build) from one it does not.
                let t0 = CACurrentMediaTime()
                view.debugTrimWidth(CGFloat(trim))
                let ms = (CACurrentMediaTime() - t0) * 1000
                let c = view.debugWidthPasses
                steps.append(.object(["trim": .number(trim), "passes": .number(Double(c.passes)), "deferred": .number(Double(c.deferred)),
                                      "ms": .number(ms), "rows": rowsJSON()]))
            }
            let c0 = view.debugWidthPasses
            return .object(["ok": .bool(!trims.isEmpty), "steps": .array(steps), "budgetMs": .number(view.debugWidthPassBudget * 1000),
                            "passes": .number(Double(c0.passes)), "deferred": .number(Double(c0.deferred))])
        case "nudge":
            // The transcript moves by dx, dy points in its pane (a pane on a fraction of a point).
            view.debugNudge(dx: CGFloat(params["dx"]?.doubleValue ?? 0.5), dy: CGFloat(params["dy"]?.doubleValue ?? 0))
            ok = true
        case "geometry":
            return .object(["ok": .bool(true), "geometry": .object(view.debugGeometry().mapValues { .number($0) })])
        case "texts":
            // What the transcript view itself holds (its MessagesLab store), oldest first, to compare
            // with the HomeStore transcript and the owner's snapshot (a message in both but not here is hidden); a stream (ask 11) last.
            let texts = view.debugMessageTexts(limit: params["limit"]?.intValue ?? 50) + view.debugStreamTexts
            return .object(["ok": .bool(true), "texts": .array(texts.map { .string($0) }),
                            "statusLine": view.debugStatusLine.map { .string($0) } ?? .null, "rebuilds": .number(Double(view.debugRebuilds)), "streams": .number(Double(view.debugStreamTexts.count)), "lineCloseAfterHandOffFires": view.debugLineCloseAfterHandOffFires.map { .number(Double($0)) } ?? .null])
        case "engine_set", "chief_control", "chief_name", "chief_tab":
            // One pick in the shown conversation's Chief settings panel (`key`: harness, model or effort;
            // no `value`: default), as its popup does (scripts/cmux-next/chief-home-fixes-live.py).
            // "chief_control": the named Chief the shown view's controls name (null: the default Chief).
            guard let host = sequence(first: view as NSView, next: \.superview).lazy.compactMap({ $0 as? HomeHostView }).first else {
                return .object(["error": .string("no Home host view")])
            }
            if params["action"]?.stringValue == "chief_name" { return .object(["ok": .bool(host.debugEditChiefName(close: params["close"]?.boolValue == true))]) }
            // chief_tab: the profile opens at `profile` (details, settings or computer; `tab` names a Home tab).
            if params["action"]?.stringValue == "chief_tab" { return .object(["ok": .bool(HomeChiefProfileTab(rawValue: params["profile"]?.stringValue ?? "").map(host.openProfile) ?? false)]) }
            if params["action"]?.stringValue == "chief_control" { return .object(["ok": .bool(true), "named": host.debugNamedChief.map { .string($0) } ?? .null]) }
            guard let key = params["key"]?.stringValue else { return .object(["error": .string("engine_set needs key")]) }
            host.debugPickEngine(key, params["value"]?.stringValue)
            ok = true
        case "stream":
            // The fixture's Chief streams `text` (its whole reply so far); `done` posts it (home-width-sweep.py).
            guard let fixture = shownFixture else { return .object(["error": .string("stream needs the Home fixture (debug.home_native_fixture.open)")]) }
            ok = fixture.debugStream(params["text"]?.stringValue ?? "", done: params["done"]?.boolValue ?? false)
        case "agent_messages":
            // The fixture's Chief run with five agents told and one report, begun `ago` s ago; `pill` clicks its pill (its workspace opens; Home never splits).
            guard let fixture = shownFixture else { return .object(["error": .string("agent_messages needs the native Home fixture (debug.home_native_fixture.open)")]) }
            ok = fixture.debugAgentMessages(notes: params["notes"]?.boolValue ?? false, open: params["open"]?.boolValue ?? false, group: params["group"]?.boolValue ?? false, step: params["step"]?.intValue ?? 0, pill: params["pill"]?.stringValue, queued: params["queued"]?.boolValue ?? false, ago: params["ago"]?.doubleValue ?? 0)
        case "live":
            // The fixture's Chief works: its typing bubble and the status line above it, one frame per
            // step of `steps` (default "Reading", "Starting agents"), the last begun `elapsed` s ago.
            guard let fixture = shownFixture else { return .object(["error": .string("live needs the native Home fixture (debug.home_native_fixture.open)")]) }
            let steps = params["steps"]?.arrayValue?.compactMap(\.stringValue) ?? ["Reading", "Starting agents"]
            ok = fixture.debugLive(steps, elapsed: params["elapsed"]?.doubleValue ?? 7)
        case "presence":
            // Who else has the fixture's conversation open (`people`: mock participant ids, default
            // three of the mock's people; `typing`: one of them types), as the owner's presence.
            guard let fixture = shownFixture else { return .object(["error": .string("presence needs the native Home fixture (debug.home_native_fixture.open)")]) }
            let people = params["people"]?.arrayValue?.compactMap(\.stringValue) ?? HomeNativeFixture.presencePeople
            ok = fixture.debugPresence(people, typing: params["typing"]?.stringValue)
        case "faces":
            // The header's faces as drawn: each initial, and whether they show.
            let drawn = view.debugHeaderFaces
            return .object(["ok": .bool(true), "initials": .array(drawn.initials.map { .string($0) }), "shown": .bool(drawn.shown)])
        case "focus": ok = view.window?.makeFirstResponder(view.primaryInput) ?? false
        case "type":
            guard let field = view.primaryInput as? NSTextView else { return .object(["error": .string("no field")]) }
            field.insertText(params["text"]?.stringValue ?? "", replacementRange: field.selectedRange())
            ok = true
        case "send":
            // A refused send is never ok: a test cannot pass on a dropped send (cx-ebm.55).
            if let refusal = view.sendDraft() { return .object(["ok": .bool(false), "refused": .string(refusal)]) }
            ok = true
        case "thread", "escape":
            // "thread": a click on the newest "N Replies" or thread preview; "escape": Esc in the field.
            // Both answer with the open thread's root (null: no thread is open).
            if params["action"]?.stringValue == "thread" { _ = view.debugOpenNewestThread() } else { view.debugEscape() }
            return treeReply(view, ok: true)
        case "reply", "post_escape", "thread_state":
            // "reply": Reply… in the newest text bubble's menu; "post_escape": a real Esc key press
            // (`outside`: the key focus on the window, not the pane); "thread_state": no input.
            switch params["action"]?.stringValue {
            case "reply": _ = view.debugReplyNewest(mine: params["mine"]?.boolValue ?? false)
            case "post_escape": view.debugPostEscape(outside: params["outside"]?.boolValue ?? false)
            default: break
            }
            return treeReply(view, ok: true)
        case "reply_text", "branch":
            // Tree threads: Reply… on the bubble whose text is `text`, or a click on "N Replies" under it.
            let text = params["text"]?.stringValue ?? ""
            return treeReply(view, ok: (params["action"]?.stringValue == "branch" ? view.debugOpenBranch(text: text) : view.debugReply(text: text)) != nil)
        case "tapback": ok = view.debugTapbackNewestIncoming(mine: params["mine"]?.boolValue ?? false)
        case "video": ok = view.debugToggleNewestVideo()
        case "scroll": view.debugScroll(by: CGFloat(params["dy"]?.doubleValue ?? -400)); ok = true
        default:
            if let out = view.debugTreeDrive(params["action"]?.stringValue ?? "", params.compactMapValues(\.stringValue)) ?? shownFixture?.debugDrive(params["action"]?.stringValue ?? "", params.compactMapValues(\.stringValue)) { return .object(out.mapValues { .string($0) }) }
            return .object(["error": .string("action must be focus, type, send, stream, tapback, video, scroll, menu, geometry, link, texts, typing, nudge, thread, escape, reply, post_escape, thread_state, reply_text, branch or permalink")])
        }
        return .object(["ok": .bool(ok)])
    }

    /// Tree threads: `ok`, the open thread (transcript id), the drill path and shown message (owner ids).
    static func treeReply(_ view: HomeNativeTranscriptView, ok: Bool) -> JSONValue {
        let s: (String?) -> JSONValue = { $0.map { .string($0) } ?? .null }
        return .object(["ok": .bool(ok), "open_thread": s(view.openThreadRoot), "thread_path": .array(view.debugOpenThreadPath.map(s)), "thread_message": s(view.openThreadMessage)])
    }
    /// `permalink {url}`: opens a message link as the docked Home's hand-off does.
    static func permalink(_ params: [String: JSONValue], services: AppServices) -> JSONValue {
        guard let link = HomeDockSelection(link: params["url"]?.stringValue ?? "") else { return .object(["error": .string("not a link")]) }
        if !services.home.dock.isClassic, let dock = HomeDockTab.view(services) { dock.open(link) } else { (services.windows.active?.topPages.views[.home] as? TopHomePageView)?.show(link) }
        return .object(["ok": .bool(true)])
    }

    static func open(services: AppServices, attachments: Bool = false, compose: Bool = false, fresh: Bool = false) -> JSONValue {
        if services.pages.provider(.homeNativeFixture) == nil { services.pages.register(DebugHomeNativeFixture(openPanel: services.openPanel, homes: services.home.chiefHomes)) }
        (services.pages.provider(.homeNativeFixture) as? DebugHomeNativeFixture)?.next = (attachments, compose)
        let window = services.windows.active, view = fresh ? services.pages.openNew(.homeNativeFixture, in: window, focus: true) : services.pages.show(.homeNativeFixture, in: window, focus: true)
        return .object(["ok": .bool(view != nil), "page": .string(InternalPageID.homeNativeFixture.rawValue)])
    }
}
#endif
