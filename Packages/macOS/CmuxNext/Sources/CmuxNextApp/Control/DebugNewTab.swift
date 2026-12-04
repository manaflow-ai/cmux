#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextPages
import CmuxNextResources
import CmuxNextSettings
import CmuxNextWakeups
import Darwin
import WebKit

/// `debug.new_tab` (DEBUG builds): the instant new tab measurements (plans/cmux-next/new-tab.md section 2.3). Never changes app focus.
///
/// `action`: `state` (each window's spare: its WebContent pid and physical footprint, and the recorded openings: spare or cold, main-thread ms),
/// `open_and_type` (`text`: in ONE main-actor turn, the New Tab Page action on the focused pane of the first window, then each character as a
/// key-down through `debug.key`'s dispatch, so no key can arrive before the page; returns the opening), `field` (the focused pane's new tab field:
/// its text and whether it has focus), `retarget` (park the spare in window `window`, as a key-window change does). `window` (an index into the main
/// windows, default 0) picks the window for `open_and_type` and `field`.
/// `open_and_leave` (`text`): in ONE main-actor turn, the New Tab Page action, a switch back to the tab the pane showed, then each character as a
/// key-down: the page is left before its field could report readiness, so its key hold must end and the keys reach the tab shown (nightly
/// 2026-10-11: they waited forever and Cmd-T opened nothing).
/// `switch_and_type` (`tab`, `text`): in ONE main-actor turn, a click on `tab` (selected in its pane, the pane focused), then each character as a
/// key-down straight through `debug.key`'s dispatch, with no wait for a key hold: a person who types at the click, while a Chromium page's focus
/// grant still waits. Returns the page's `page_ready` at the click and whether the window held each key; with `probe`, only the report; without `tab`, the focused pane's tabs.
/// `drop_spare` drops the prewarmed spare, so the next opening loads cold; with `slow`, WebKit's setup is also marked slow.
@MainActor
enum DebugNewTab {
    static func handle(_ params: [String: JSONValue], _ services: AppServices?) async -> JSONValue {
        guard let services else { return .null }
        switch params["action"]?.stringValue ?? "state" {
        case "state": return await state(services)
        case "open_and_type": return openAndType(params, services: services)
        case "open_and_leave": return openAndType(params, services: services, leave: true)
        case "switch_and_type": return switchAndType(params, services: services)
        case "field": return await field(params, services)
        case "bench_close", "bench_bang", "bench_open", "bench_settings":
            guard let controller = controller(params, services) else { return .object(["error": .string("no such window")]) }
            if params["action"]?.stringValue == "bench_settings" { return await DebugNewTabBench.settings(controller, services) }
            if params["action"]?.stringValue == "bench_close" { return await DebugNewTabBench.close(params, controller, services) }
            return params["action"]?.stringValue == "bench_open" ? await DebugNewTabBench.open(params, controller, services) : await DebugNewTabBench.bang(params, controller, services)
        case "bench_create":
            // Cmd-N / Cmd-T / Cmd-D / Cmd-Shift-D: key to visible and to confirmed (instant-new-surfaces).
            guard let controller = controller(params, services) else { return .object(["error": .string("no such window")]) }
            return await DebugInstantCreateBench.run(params, controller, services)
        case "frame_strip":
            guard let controller = controller(params, services) else { return .object(["error": .string("no such window")]) }
            return await DebugFrameStrip.run(params, controller, services)
        case "drop_spare":
            // The next opening loads cold, as after memory pressure (scripts/ci/frame-pacing/golden.py).
            services.newTabSpares.dropAll(); if params["slow"]?.boolValue == true { services.newTabSpares.webKit.markSlow() } // `slow`: as a spare that took over 1 s
            return await state(services)
        case "capacity": // how many spares the pool keeps (A/B of one against two); `awake`: its parked pages never report hidden (A/B)
            services.newTabSpares.capacity = params["count"]?.intValue ?? 1
            if let awake = params["awake"]?.boolValue { for spare in services.newTabSpares.spares { spare.debugKeepsPageAwake = awake } }
            return await state(services)
        case "retarget":
            // What a key-window change does, for no-activate runs whose windows never become key.
            guard let window = controller(params, services)?.window else { return .object(["error": .string("no such window")]) }
            services.newTabSpares.retarget(window)
            return await state(services)
        default:
            return .object(["error": .string("unknown action; use state, open_and_type, open_and_leave, field, capacity")])
        }
    }

    /// Reads the main-actor state in one turn, then the spare's footprint (`proc_pid_rusage`, a system call) on a
    /// ``BackgroundWork`` system lane: a diagnostic never runs one on the main thread.
    private static func state(_ services: AppServices) async -> JSONValue {
        let pool = services.newTabSpares
        let omnibar = NewTabPage.omnibar(services, excluding: nil)
        // Ready: the page asked for its handshake, so it is loaded and rendered.
        let parked = pool.spares.map { (["window": $0.window.map { .number(Double($0.windowNumber)) } ?? .null, "ready": .bool($0.model.hasHandshake)] as [String: JSONValue], $0.webKitViewIfLoaded.flatMap(WebContentProcess.identifier(of:))) }
        var report: [String: JSONValue] = [
            "openings": .array(pool.openings.map(opening)),
            "capacity": .number(Double(pool.capacity)),
            "target_window": pool.target.map { .number(Double($0.windowNumber)) } ?? .null,
            "last_retarget_ms": pool.lastRetargetMilliseconds.map { .number($0) } ?? .null,
            "last_recycle_refusal": pool.lastRecycleRefusal.map { .string($0) } ?? .null, "memory_pressure": .bool(pool.pressured), // no spare until a warm reads normal
            "cef_pages_total": .number(Double(PageRegistry.pages().filter { $0.engineDecision.engine == .cef }.count)),
            "cef_pages_with_webkit": .number(Double(PageRegistry.pages().filter { $0.engineDecision.engine == .cef && $0.webKitViewIfLoaded != nil }.count)),
            "context_encodes": .number(Double(services.agentTabs.paneShared.newTabText.encodes)), // JSON texts of the shared New Tab context since launch
            "new_tab_frames": .array(AgentPaneNewTabFrame.shared.sizesHeld.map { .string("\(Int($0.width))x\(Int($0.height))") }),
            "focused_content_size": .string(services.windows.active?.content?.focusedPane.map { "\(Int($0.view.contentHost.bounds.width))x\(Int($0.view.contentHost.bounds.height))" } ?? "none"),
            // What a New Tab page opened now would suggest: its open tabs, other workspaces, and recent pages (address, has an icon).
            "omnibar_tabs": .array(omnibar.tabs.map { .object(["title": .string($0.title), "workspace": $0.workspace.map(JSONValue.string) ?? .null]) }),
            "omnibar_workspaces": .array(omnibar.workspaces.map { .object(["id": .string($0.id), "name": .string($0.name)]) }), "omnibar_history": .array(omnibar.recentPageIcons.map { .object(["url": .string($0.url), "icon": .bool($0.icon)]) }),
        ]
        var spares: [JSONValue] = []
        for (base, pid) in parked {
            var entry = base
            entry["pid"] = pid.map { .number(Double($0)) }
            if let pid {
                let bytes = try? await services.work.run(.bestEffort, mayBlock: .system) { ProcessUsage.sample(pid)?.physFootprint }
                entry["footprint_mb"] = bytes.map { .number(Double($0) / 1_048_576) } ?? .null
            }
            spares.append(.object(entry))
        }
        report["spares"] = .array(spares)
        return .object(report)
    }

    private static func opening(_ opening: NewTabSparePool.Opening) -> JSONValue {
        .object(["spare": .bool(opening.spare), "idle": .bool(opening.idle), "cross_window": .bool(opening.crossWindow), "refit": .bool(opening.refit),
                 "ms": .number(opening.milliseconds)])
    }

    /// The window `index` (`window` param, an index into the main windows), else the first.
    private static func controller(_ params: [String: JSONValue], _ services: AppServices) -> WindowController? {
        let controllers = services.windows.controllers, index = params["window"]?.intValue ?? 0
        return controllers.indices.contains(index) ? controllers[index] : nil
    }

    private static func openAndType(_ params: [String: JSONValue], services: AppServices, leave: Bool = false) -> JSONValue {
        let text = params["text"]?.stringValue ?? ""
        let target = controller(params, services)
        guard let pane = target?.content?.focusedPane else { return .object(["error": .string("no focused pane")]) }
        let shown = pane.currentTabKey
        pane.newTabPage()
        if leave, let shown { pane.select(StripTabID(shown)) }
        // Where the first key goes: the adopted page's web view, or a stale responder.
        let responder = pane.view.window?.firstResponder.map { String(describing: type(of: $0)) } ?? "none"
        for character in text { _ = DebugKey.send(["key": .string(String(character))].merging(target.map { ["window": .string($0.state.id)] } ?? [:]) { $1 }, services: services) }
        return .object([
            "opening": services.newTabSpares.openings.last.map(opening) ?? .null,
            "first_responder": .string(responder),
            "holding": .bool(services.keyRouter.newTabInputCoordinator.isHolding(in: pane.view.window)),
        ])
    }

    private static func switchAndType(_ params: [String: JSONValue], services: AppServices) -> JSONValue {
        guard let target = controller(params, services), let content = target.content else { return .object(["error": .string("no window")]) }
        guard let tab = params["tab"]?.stringValue else { return .object(["tabs": .array(content.focusedPane?.pane.tabs.map { JSONValue.object(["id": .string($0.id), "browser": .bool($0.kind == .browser)]) } ?? [])]) }
        guard let pane = content.panes.values.first(where: { $0.orderedIDs.contains(StripTabID(tab)) }) else { return .object(["error": .string("no pane shows that tab")]) }
        if params["probe"]?.boolValue != true { pane.select(StripTabID(tab)); PaneHandlers.focus(pane.layoutPaneID, in: content) }
        var ready: JSONValue = .null, ask: JSONValue = .null
        if case .browser(let entry)? = pane.currentContent, entry.tab.id.rawValue == tab { (ready, ask) = (.bool(entry.tab.pageReady), (entry.tab as? CEFTab).map { .string($0.focusAskState) } ?? .null) }
        let held = (params["text"]?.stringValue ?? "").map { character -> JSONValue in _ = DebugKey.send(["key": .string(String(character)), "window": .string(target.state.id)], services: services); return .bool(services.keyRouter.creationInputCoordinator.isHolding(in: target.window)) }
        return .object(["page_ready": ready, "held": .array(held), "app_active": .bool(NSApp.isActive), "focus_ask": ask, "first_responder": .string(target.window?.firstResponder.map { String(describing: type(of: $0)) } ?? "none")])
    }

    private static func field(_ params: [String: JSONValue], _ services: AppServices, before: String = "") async -> JSONValue {
        guard let pane = controller(params, services)?.content?.focusedPane, let key = pane.currentTabKey,
              let view = services.agentTabs.existingView(key) else {
            return .object(["error": .string("the focused pane shows no agent page")])
        }
        let script = """
            \(before)
            const field = document.querySelector('.nt-field, .acpmux-newtab-field');
            return JSON.stringify({ text: field ? (field.acpmuxMarkdownField?.plainText() ?? field.value) : null,
                                    focused: !!field && field.contains(document.activeElement) });
            """
        guard let text = try? await view.callPageScript(script) as? String,
              let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)), let value = JSONValue(foundation: object) else {
            return .object(["error": .string("the page returned no JSON")])
        }
        return value
    }
}
#endif
