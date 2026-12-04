import CmuxNextAgentActivity
import CmuxNextAgentLanes
import CmuxNextControl
import CmuxNextDesign
import CmuxNextLayout
import CmuxNextSettings
import CmuxNextTabs
import Foundation

// Input verification over the control socket (plans/cmux-next/input-spec.md):
// `debug.desync` (invariant check and captured reports), `debug.journal`
// (the ring), `debug.replay` (journal against the pure reducers), and in
// DEBUG builds `debug.mouse` (synthesized mouse input).
extension AppControl {
    #if DEBUG || CMUX_BENCH_HOOKS
    /// `debug.mouse`: synthesized mouse input for one of this process's windows (`DebugMouse`). Its body posts events,
    /// which run after its frame as a person's do, and moves the synthesized pointer: it leaves the control snapshot
    /// fresh, so a drag bench's request per frame maps no topology (RESIZE MAIN BUDGET).
    static func debugMouseMethod(_ services: AppServices) -> ControlMethod {
        ControlMethod.mainActor("debug.mouse") { [weak services] call in
            guard let services else { return .value(.null) }
            if let refusal = DebugDialog.syntheticInputRefusal(onlyCancels: false) { return .value(refusal) }
            return .value(DebugMouse.send(call.params, services: services))
        }.leavingSnapshotFresh()
    }
    #endif

    func registerInputMethods(_ services: AppServices) {
        service?.router.register([
            .mainActor("debug.desync") { [weak services] call in
                guard let monitor = services?.input.monitor else { return .value(.null) }
                return .value(Self.desync(call.params, monitor: monitor))
            },
            .mainActor("debug.journal") { call in .value(Self.journal(call.params)) },
            .mainActor("debug.replay") { [weak services] call in
                let source = call.params["source"]?.stringValue ?? "journal"
                let entries: [InputJournalEntry]
                if source == "report" {
                    guard let report = services?.input.monitor?.reports.last else { return .value(["error": "no desync report"]) }
                    entries = report.journal
                } else {
                    entries = InputJournal.shared.entries()
                }
                return .value(Self.encode(InputReplay.replay(entries)))
            },
        ])
        #if DEBUG || CMUX_BENCH_HOOKS
        service?.router.register([
            // This app's own light/dark override (never the system's).
            .mainActor("debug.appearance") { call in .value(DebugAppearance.handle(call.params)) },
            // A patterned window behind one of the app's windows, for captures of its translucency.
            .async("debug.capture_backdrop") { [weak services] call in
                let pattern = call.params["pattern"]?.stringValue.flatMap(CaptureBackdropPattern.init(name:))
                let image = await pattern?.imageData()
                guard let services = await MainActor.run(body: { services }) else { return .null }
                return await DebugWindowSnapshot.captureBackdrop(call.params, pattern: pattern, image: image, services: services)
            },
            Self.debugMouseMethod(services),
            // The cursor the app shows now, by name (NSCursor.debugName), and the window server's.
            .mainActor("debug.cursor") { _ in .value(.object(LayoutRootView.debugCursorReport().mapValues(JSONValue.string))) },
            // The Home data path (homeRouter) from the socket (DebugHomeAPI).
            .async("debug.home.api") { [weak services] call in
                guard let services = await MainActor.run(body: { services }) else { return .null }
                return await DebugHomeAPI.handle(call.params, services: services)
            }.withDeadline(.fixed(.seconds(30))),
            .mainActor("debug.home.sidebar_fixture") { [weak services] call in .value(services.map { DebugHomeSidebarFixture.handle(call.params, services: $0) } ?? .null) },
            .mainActor("debug.scale_fixture") { [weak services] call in
                // `held`: that many Cloud workspace ids held as starts in the making, so the fronted chats are not
                // empty and every tab that goes asks them (`CloudFrontedChats.gone`), as in a session with a Cloud chat.
                for index in 0..<min(8, max(0, call.params["held"]?.intValue ?? 0)) { services?.agentTabs.frontedChats.hold("scale-fixture-held-\(index)") }
                return .value(JSONValue(foundation: SidebarScaleFixture.handle(.init(chiefs: call.params["chiefs"]?.intValue, sessions: call.params["sessions"]?.arrayValue?.compactMap(\.stringValue), tick: call.params["tick"]?.intValue, clear: call.params["clear"]?.boolValue), localHost: services?.agentTabs.localHost, workspaces: services?.daemon.store.workspaces ?? [])) ?? .null) }, // DEBUG bench fixture (scripts/cmux-next/scale-fixture-bench.py)
            // Fixture Chief subagents under the sidebar's top Chief row (captures of their rows).
            .mainActor("debug.chief.subagent_fixture") { call in .value(.number(Double((try? AgentLaneStore.chief.applyDebugChiefSubagents(json: JSONEncoder().encode(call.params))) ?? -1))) }, // main-actor-ok: DEBUG fixture params, a few rows
            .mainActor("debug.tab_drag") { [weak services] _ in .value(services.map { DebugTabDrag.report(services: $0) } ?? .null) },
        ])
        #endif
    }

    /// Params: `check` (run the world invariants now), `report` (capture a
    /// report now when something is broken; `force` even when nothing is),
    /// `clear`, `full` (the latest report in full).
    private static func desync(_ params: [String: JSONValue], monitor: InputInvariantMonitor) -> JSONValue {
        if params["clear"]?.boolValue == true { monitor.clear() }
        var fields: [String: JSONValue] = [:]
        if params["check"]?.boolValue == true || params["report"]?.boolValue == true, let result = monitor.check() {
            fields["check"] = encode(result)
            if params["report"]?.boolValue == true, !result.violations.isEmpty || params["force"]?.boolValue == true {
                monitor.record(result.violations)
            }
        }
        fields["checks"] = .number(Double(monitor.checks))
        fields["count"] = .number(Double(monitor.reportCount))
        fields["directory"] = monitor.directory.map(JSONValue.string) ?? .null
        fields["reports"] = .array(monitor.reports.map { report in
            .object([
                "id": .string(report.id),
                "path": monitor.url(of: report).map(JSONValue.string) ?? .null,
                "violations": .array(report.summary.map(JSONValue.string)),
            ])
        })
        if params["full"]?.boolValue == true, let latest = monitor.reports.last { fields["latest"] = encode(latest) }
        return .object(fields)
    }

    /// Params: `last` (entries, default 200), `clear`, `marker` (appends a marker entry first).
    /// An entry the encoder refuses comes back as `{seq, window, encodeError}`, never as a null page.
    static func journal(_ params: [String: JSONValue], in journal: InputJournal = .shared) -> JSONValue {
        if let marker = params["marker"]?.stringValue { journal.append(window: nil, .marker(marker)) }
        if params["clear"]?.boolValue == true { journal.clear() }
        let last = params["last"]?.intValue ?? 200
        let entries = JSONValue.array(encodingEach: journal.entries(last: last), with: DesyncReport.encoder) { entry, error in
            ["seq": .number(Double(entry.seq)), "window": entry.window.map(JSONValue.string) ?? .null, "encodeError": .string("\(error)")]
        }
        return .object(["stats": encode(journal.stats), "entries": entries])
    }

    static func encode(_ value: some Encodable) -> JSONValue {
        guard let data = try? DesyncReport.encoder.encode(value) else { return .null }
        return (try? JSONValue.parse(data)) ?? .null
    }
}
