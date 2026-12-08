#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextControl
import struct CmuxNextDaemon.ProvisionalPane
import struct CmuxNextDaemon.ProvisionalTab
import CmuxNextFocus
import CmuxNextPages
import CmuxNextResources
import CmuxNextSettings
import CmuxNextSidebar
import CmuxNextWakeups
import Darwin
import WebKit
import os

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
        case "capacity":
            // How many spares the pool keeps (A/B of one against two on one build).
            services.newTabSpares.capacity = params["count"]?.intValue ?? 1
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
        let parked = pool.spares.map { (["window": $0.window.map { .number(Double($0.windowNumber)) } ?? .null, "ready": .bool($0.model.hasHandshake), "facts": .object($0.spareFacts.mapValues { .number($0) })] as [String: JSONValue], $0.webKitViewIfLoaded.flatMap(WebContentProcess.identifier(of:))) }
        var report: [String: JSONValue] = [
            "openings": .array(pool.openings.map(opening)), "pictures": .object(AgentPaneNewTabFrame.shared.report.mapValues { .number($0) }), "web_setup": .string("\(pool.webKit.state)"),
            "capacity": .number(Double(pool.capacity)), "events": .array(pool.slot.journal.lines.map(JSONValue.string)), // what the queue did, in order
            "target_window": pool.target.map { .number(Double($0.windowNumber)) } ?? .null,
            "last_retarget_ms": pool.lastRetargetMilliseconds.map { .number($0) } ?? .null, "parked": .object(pool.spareFrames.parkedReport(pool.parking, refills: pool.refills.counts, target: pool.targetPaneSize).mapValues { .number($0) }), // parked pages' layouts and flips
            "last_recycle_refusal": pool.lastRecycleRefusal.map { .string($0) } ?? .null, "memory_pressure": .bool(pool.pressured), // no spare until a warm reads normal
            "cef_pages_total": .number(Double(PageRegistry.pages().filter { $0.engineDecision.engine == .cef }.count)),
            "cef_pages_with_webkit": .number(Double(PageRegistry.pages().filter { $0.engineDecision.engine == .cef && $0.webKitViewIfLoaded != nil }.count)),
            // How many times the app made the JSON text of a New Tab context's shared part since its launch.
            "context_encodes": .number(Double(services.agentTabs.paneShared.newTabText.encodes)),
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

/// `debug.action_stages {run | key, modifiers, expect, args?, target?, content?, key_target?, sent_at?, timeout_ms?, window?}` (bench builds):
/// one action as a person's (`key`: through `debug.key`'s dispatch, `key_target` its `target`; `run`: an action id, in `window` when named), timed
/// stage by stage (``ActionStageRun``: dispatched, handler, local, commit, chrome, work_done, ack, content, focus, and `input_wait_ms`).
/// `expect` names what shows once the action applied: a kind of ``ActionStageShot`` (the workspace shown and its focused pane) or of
/// ``ActionStageSurround`` (the sidebar, a row, a group, the windows, the palette). `{read: true, target?}` runs nothing and answers what those
/// compare. `content`: `prompt` (a new terminal's first prompt drawn), `none`, a mode of ``ActionStageSurround``, else the content's own readiness.
/// The reply adds `workspace` (the one shown after), `content_kind`, the dispatch's answer (`dispatch`), a refusal's own text (`refusal`), `after`
/// (the surround read after), the action budget's sample (`action_commit_ms`), the terminal's marks (`terminal_ms`) and the handler's `spans`.
extension DebugNewTab {
    static func stagesMethod(_ services: AppServices) -> ControlMethod {
        ControlMethod.async("debug.action_stages") { [weak services] call in await DebugNewTab.stages(call.params, services) }.withDeadline(.fixed(.seconds(45)))
    }

    /// What `expect` compares in the window's content, read in one turn.
    private static func stageShot(_ controller: WindowController) -> ActionStageShot {
        let content = controller.content, focused = content?.focusedPane
        var shot = ActionStageShot()
        (shot.workspace, shot.name, shot.panes) = (content?.workspace.id, content?.workspace.displayName, content?.panes.count ?? 0)
        (shot.pane, shot.tab, shot.tabs) = (focused.map(ObjectIdentifier.init), focused?.currentTabKey, focused?.stripModel.tabs.map(\.id.rawValue) ?? [])
        (shot.zoomed, shot.frame) = (content?.layoutModel.screens.contains { $0.zoomed } ?? false, focused?.view.frame ?? .zero)
        return shot
    }

    /// What `expect` compares around the content, as a read to repeat; the run's `target` (a row, a group) is found once, here.
    /// The stage timer repeats it inside the time it measures: stored state and lookups by id, no walk of the workspaces (the first
    /// read of a row after the rows changed builds the sidebar's own order and row indexes, as its next reader would). `read` adds
    /// what only a `{read: true}` answer holds: the group's row count, the row's group, each window's space.
    private static func stageSurround(_ params: [String: JSONValue], _ controller: WindowController, _ services: AppServices,
                                      read: Bool = false) -> @MainActor () -> ActionStageSurround {
        let target = params["target"]?.stringValue.flatMap { ActionTargetRef(parsing: $0) }
        let workspace = target?.kind == .workspace ? target.flatMap { services.workspace(id: $0.id) } : nil
        let row = workspace.map { SidebarWorkspaceID($0.id) }
        // As the fold actions find their group (`WorkspaceGroupHandlers.setCollapsed`).
        let group = target?.kind == .workspaceGroup ? target.flatMap { (try? AppActionContext(services: services).shownGroup(ActionInvocation(target: $0)))?.id } : nil
        return {
            let model = controller.sidebar.model, window = controller.window, palette = services.palette
            var now = ActionStageSurround()
            (now.sidebarHidden, now.railOpen) = (model.isHidden, model.isRailOpen)
            if let row { (now.rowPosition, now.rowArchived) = (model.workspaceOrder.position(of: row), model.workspace(row)?.isArchived) }
            if let group { now.groupFolded = model.group(group)?.isCollapsed }
            now.fullScreen = window?.styleMask.contains(.fullScreen) ?? false
            now.inTransition = controller.isEnteringFullScreen || (window as? ShellWindow)?.isLeavingFullScreen == true
            (now.windows, now.paletteOpen) = (services.windows.controllers.count, palette.isVisible)
            (now.paletteQuery, now.paletteRanking) = (palette.model.query, palette.model.isRanking)
            guard read else { return now }
            now.groupRows = group.flatMap { model.group($0) }?.workspaces.count
            now.rowGroup = workspace.flatMap { AppActionContext(services: services).personalGroupID(of: $0) }?.rawValue
            now.spaces = services.windows.controllers.map { ActionStageSurround.Window(id: $0.state.id, space: $0.state.profileID.rawValue) }
            return now
        }
    }

    /// The focused pane shows its selected tab's content, ready: a terminal drew (a new one: its first prompt, `prompted`),
    /// a browser's page painted or loaded, a chat's page painted and shook hands; any other content is in the pane.
    private static func stageContentReady(_ controller: WindowController, _ services: AppServices, prompted: Bool?) -> Bool {
        guard let pane = controller.content?.focusedPane, pane.view.hostsContent, let content = pane.currentContent else { return false }
        switch content {
        case .terminal(let entry): return prompted ?? (entry.gate == nil && entry.session.surfaceView.hasDrawnFrame)
        case .browser(let entry):
            if case .finished = entry.tab.state.phase { return true }
            return services.cache.cef.benchMarks.firstPaints[entry.tab.id.rawValue] != nil
        case .agent(let view): return view.isShownReady
        default: return true
        }
    }

    /// The daemon's pane and tab replaced the stand-ins in the focused pane.
    private static func stageAcked(_ controller: WindowController) -> Bool {
        guard let pane = controller.content?.focusedPane else { return true }
        if ProvisionalPane.isStandIn(pane.pane.handle) { return false }
        guard let tab = pane.currentTabKey else { return true }
        return !ProvisionalTab.isProvisional(tab)
    }

    /// A picture where content belongs: the window or the focused pane keeping what showed before, or a launch image.
    private static func stageStandIn(_ controller: WindowController) -> String? {
        if controller.root.paintHold.kept != nil { return "window_kept_picture" }
        guard let view = controller.content?.focusedPane?.view else { return nil }
        if view.paintHold.kept != nil { return "pane_kept_picture" }
        return view.launchImageView != nil ? "launch_image" : nil
    }

    /// The focus model names the focused pane, and AppKit's first responder (or a Chromium page's own window) is in it.
    private static func stageFocused(_ controller: WindowController) -> Bool {
        guard let pane = controller.content?.focusedPane, controller.focus.state.resolved.pane == pane.paneKey else { return false }
        switch FocusResponderClassifier.classify(controller.window?.firstResponder, in: controller) {
        case .content(let key), .addressBar(let key): return key == pane.paneKey
        default: return controller.focusApplier.focusedChildWindowPageID != nil
        }
    }

    static func stages(_ params: [String: JSONValue], _ services: AppServices?) async -> JSONValue {
        guard let services, let controller = controller(params, services) else { return .object(["error": .string("no such window")]) }
        if params["read"]?.boolValue == true {
            let shot = stageShot(controller), kind: String? = controller.content?.focusedPane?.currentContent?.kind.rawValue
            return stageSurround(params, controller, services, read: true)().read(workspace: shot.workspace, panes: shot.panes, tab: shot.tab, tabs: shot.tabs, contentKind: kind)
        }
        guard let expect = params["expect"]?.stringValue, params["run"]?.stringValue != nil || params["key"]?.stringValue != nil else {
            return .object(["error": .string("expect and one of run, key are required")])
        }
        let before = stageShot(controller), runs = services.actionBudget.runCount, mode = params["content"]?.stringValue
        let traced = mode == "prompt" && NewTerminalTrace.shared.begin(), prompted = OSAllocatedUnfairLock(initialState: false)
        if traced { NewTerminalTrace.shared.markAction() }
        // task-owner: waits for the traced terminal's first prompt (or the trace's end below), then sets the flag the content probe reads.
        let prompt: Task<Void, Never>? = traced ? Task { if await NewTerminalTrace.shared.waitForPrompt(timeout: .seconds(30)) { prompted.withLock { $0 = true } } } : nil
        services.cache.cef.benchMarks.arm { _, _ in }
        BenchSpans.begin()
        var dispatch = JSONValue.null, refusal: String?
        // A kind for the sidebar, the windows or the palette reads those; every other kind reads the focused pane, as before.
        let surround = stageSurround(params, controller, services), around = ActionStageSurround.kinds.contains(expect) ? surround() : nil
        let changed: @MainActor () -> Bool = {
            around.map { surround().changed(expect, since: $0) } ?? stageShot(controller).changed(expect, since: before)
        }
        let sawPrompt: @MainActor () -> Bool? = { traced ? prompted.withLock { $0 } : nil }
        var content: (@MainActor () -> Bool)?, focused: (@MainActor () -> Bool)?
        if ActionStageSurround.settles(mode) { content = { surround().settled(mode) } } else if mode != "none" { content = { stageContentReady(controller, services, prompted: sawPrompt()) } }
        if params["focus"]?.boolValue != false { focused = { stageFocused(controller) } }
        let dispatchedAt: @MainActor () -> UInt64? = { services.actionBudget.recent(16).last(where: { $0.sequence >= runs })?.startUptimeNanos }
        let probes = ActionStageRun.Probes(changed: changed, acked: { stageAcked(controller) }, content: content, focused: focused,
                                           dispatchedAt: dispatchedAt, standIn: { stageStandIn(controller) })
        let reply = await ActionStageRun().run(id: params["id"]?.stringValue ?? params["run"]?.stringValue ?? "key", sentAt: params["sent_at"]?.doubleValue,
                                       timeoutMilliseconds: params["timeout_ms"]?.doubleValue ?? 10_000, probes: probes) {
            var ran = true
            // A run that names its window acts on it, as that window's key does (`DebugKey.send`): Close Window and Full Screen act on the active window.
            let keyWindow = services.keyWindowSource
            if params["key"] == nil, params["window"] != nil, let window = controller.window { services.keyWindowSource = { [window] in window } }
            defer { services.keyWindowSource = keyWindow }
            var unavailable: String?
            let work = services.registry.capturingRun {
                let said = services.registry.reportingRefusal {
                    if let key = params["key"] {
                        var press: [String: JSONValue] = ["key": key, "modifiers": params["modifiers"] ?? .array([]), "window": .string(controller.state.id)]
                        press["timestamp"] = params["sent_at"]
                        press["target"] = params["key_target"]
                        dispatch = DebugKey.send(press, services: services)
                        ran = dispatch["error"] == nil && dispatch["refused_action"] == nil
                    } else if let run = params["run"]?.stringValue {
                        let arguments = (params["args"]?.objectValue ?? [:]).compactMapValues { value -> ActionValue? in
                            value.stringValue.map(ActionValue.string) ?? value.boolValue.map(ActionValue.bool) ?? value.intValue.map(ActionValue.int)
                        }
                        let target = params["target"]?.stringValue.flatMap { ActionTargetRef(parsing: $0) }
                        ran = services.registry.perform(ActionID(rawValue: run), invocation: ActionInvocation(target: target, arguments: arguments, origin: .user))
                        if !ran { unavailable = services.registry.unavailableReason(for: ActionID(rawValue: run)) }
                    }
                }
                refusal = said ?? unavailable
            }.work
            return ran ? work : nil
        }
        let spans = BenchSpans.end(), sample = services.actionBudget.recent(16).last(where: { $0.sequence >= runs })
        services.cache.cef.benchMarks.arm(nil)
        prompt?.cancel()
        let terminal = traced ? NewTerminalTrace.shared.finish(timedOut: !prompted.withLock { $0 }) : nil
        guard case .object(var result) = reply else { return reply }
        let kind: String? = controller.content?.focusedPane?.currentContent?.kind.rawValue
        result["expect"] = .string(expect)
        result["dispatch"] = dispatch
        if let refusal { result["refusal"] = .string(refusal) }
        if around != nil { result["after"] = .object(surround().json) }
        result["workspace"] = controller.content.map { JSONValue.string($0.workspace.id) } ?? JSONValue.null
        result["content_kind"] = kind.map { JSONValue.string($0) } ?? JSONValue.null
        result["action"] = sample.map { JSONValue.string($0.id.rawValue) } ?? JSONValue.null
        result["action_commit_ms"] = sample.map { JSONValue.number($0.milliseconds) } ?? JSONValue.null
        result["action_committed"] = sample.map { JSONValue.bool($0.outcome == .committed) } ?? JSONValue.null
        if let terminal {
            var marks: [String: JSONValue] = [:]
            for mark in NewTerminalTrace.Mark.allCases { marks[mark.name] = terminal.milliseconds(mark).map { JSONValue.number($0) } ?? JSONValue.null }
            result["terminal_ms"] = JSONValue.object(marks)
        }
        let rows: [JSONValue] = spans.prefix(96).map { span in JSONValue.object(["name": JSONValue.string(span.name), "at": JSONValue.number(span.start), "ms": JSONValue.number(span.milliseconds)]) }
        result["spans"] = JSONValue.array(rows)
        return .object(result)
    }
}
#endif
