import AppKit
import CmuxSwiftRender
import SwiftUI

/// The surface style a JS sidebar requests via `sidebar(fn, { surface: ... })`.
/// Hosts read it to swap their opaque backdrop for translucent material.
public struct CustomSidebarSurfacePreferenceKey: PreferenceKey {
    public static let defaultValue: String? = nil
    public static func reduce(value: inout String?, nextValue: () -> String?) {
        value = nextValue() ?? value
    }
}

/// Mounts one `.js` custom sidebar: owns its ``SidebarJSRuntime`` and renders
/// its retained scene.
///
/// The program runs once per source revision; afterwards only changed data
/// keys cross into the runtime (per-key value diff), and only the scene nodes
/// whose props actually changed invalidate views. This is the fine-grained
/// lane: no per-tick re-parse, no full-tree swap.
public struct JSSidebarHostView: View {
    private let source: String
    private let dataContext: [String: SwiftValue]
    private let dispatch: SidebarActionDispatch

    @State private var engine: JSSidebarEngine

    /// Creates the host for one JS sidebar program.
    ///
    /// - Parameters:
    ///   - source: The sidebar program (contents of `<name>.js`).
    ///   - dataContext: Live, read-only values exposed to the program as
    ///     `data.<key>()` signals.
    ///   - dispatch: Runs `cmux(...)`/`openURL(...)` actions on the host.
    public init(
        source: String,
        dataContext: [String: SwiftValue],
        dispatch: SidebarActionDispatch,
        clock: any Clock<Duration> = ContinuousClock()
    ) {
        self.source = source
        self.dataContext = dataContext
        self.dispatch = dispatch
        _engine = State(initialValue: JSSidebarEngine(clock: clock))
    }

    public var body: some View {
        Group {
            if let message = engine.errorMessage {
                errorView(message)
            } else if let rootId = engine.rootId {
                SceneNodeView(nodeId: rootId)
                    .environment(\.sceneStore, engine.store)
                    .environment(\.sceneEventSink, engine.eventSink)
                    .preference(
                        key: CustomSidebarSurfacePreferenceKey.self,
                        value: engine.store?.node(rootId)?.string("surface")
                    )
            } else {
                Color.clear.frame(height: 1)
            }
        }
        .onAppear { engine.resumeClock() }
        .onDisappear { engine.stopClock() }
        .onChange(of: SyncTrigger(source: source, dataContext: dataContext), initial: true) { _, trigger in
            engine.sync(source: trigger.source, dataContext: trigger.dataContext, dispatch: dispatch)
        }
    }

    private func errorView(_ message: String) -> some View {
        // Surface program errors on stderr for lab/debug runs, where the
        // error view itself can't be seen.
        if ProcessInfo.processInfo.environment["CMUX_SIDEBAR_MARQUEE_DEBUG"] == "1" {
            FileHandle.standardError.write(Data("sidebar error: \(message)\n".utf8))
        }
        return VStack(alignment: .leading, spacing: 6) {
            Label(
                String(localized: "sidebar.custom.error", defaultValue: "Sidebar error", bundle: .module),
                systemImage: "exclamationmark.triangle.fill"
            )
            .cmuxFont(.caption, weight: .bold)
            .foregroundStyle(.orange)
            Text(message)
                .cmuxFont(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SyncTrigger: Equatable {
    let source: String
    let dataContext: [String: SwiftValue]
}

/// The state half of ``JSSidebarHostView``: restarts the runtime when the
/// source changes and pushes per-key data diffs otherwise.
@MainActor
@Observable
final class JSSidebarEngine {
    private var runtime: SidebarJSRuntime?
    private var lastSource: String?
    private var lastData: [String: SwiftValue] = [:]
    @ObservationIgnored private var clockTask: Task<Void, Never>?
    @ObservationIgnored private var clockEnabled = true
    private let clock: any Clock<Duration>

    init(clock: any Clock<Duration> = ContinuousClock()) {
        self.clock = clock
    }

    deinit { clockTask?.cancel() }

    var isClockRunning: Bool { clockTask != nil }

    var errorMessage: String? { runtime?.errorMessage }
    var rootId: String? { runtime?.store.rootId }
    var store: SceneStore? { runtime?.store }

    var eventSink: SceneEventSink {
        SceneEventSink { [weak self] nodeId, event, payload in
            // Any interaction outside an active inline editor ends the edit
            // (blur-commits): clicking a SwiftUI row never moves AppKit first
            // responder off the NSTextField by itself, so resign it here.
            // The field's own submit/cancel/edit events must not re-blur -
            // "edit" fires on every keystroke of a live search field.
            // Drag feedback is informational, including when list disposal
            // clears it while an unrelated editor remains active.
            if event != "submit", event != "cancel", event != "edit", event != "dragChange",
               let window = NSApp.keyWindow,
               window.firstResponder is NSTextView {
                window.makeFirstResponder(nil)
            }
            // A click may focus a text field its handler creates (a rename
            // editor), but only if focus stays put; see SceneAutofocusGate.
            guard let self, let runtime = self.runtime else { return }
            runtime.store.autofocusGate.deliver(event) {
                runtime.dispatchEvent(nodeId: nodeId, event: event, payload: payload)
            }
        }
    }

    func sync(source: String, dataContext: [String: SwiftValue], dispatch: SidebarActionDispatch) {
        // Clocks belong to this renderer. Host data must never overwrite the
        // local clock or reintroduce a once-per-second workspace projection.
        let hostData = dataContext.filter { $0.key != "clock" }
        if source != lastSource || runtime == nil {
            lastSource = source
            let candidate = SidebarJSRuntime()
            candidate.dispatch = dispatch
            candidate.onDataDependenciesChanged = { [weak self, weak candidate] in
                guard let self, let candidate, self.runtime === candidate else { return }
                self.updateClockScheduling()
            }
            var initialData = hostData
            initialData["clock"] = SwiftValue.sidebarClock()
            if candidate.start(source: source, initialData: initialData) || runtime?.store.rootId == nil {
                runtime = candidate
                lastData = hostData
            }
            // An invalid save keeps the previous working runtime and its
            // subscriptions, but it must still receive fresh workspace data.
        }
        runtime?.dispatch = dispatch
        guard let runtime, runtime.errorMessage == nil else {
            updateClockScheduling()
            return
        }
        for (key, value) in hostData where lastData[key] != value {
            runtime.updateData(key: key, value: value)
        }
        for key in lastData.keys where hostData[key] == nil {
            runtime.updateData(key: key, value: .null)
        }
        lastData = hostData
        updateClockScheduling()
    }

    func resumeClock() {
        clockEnabled = true
        // A hidden renderer may have paused for minutes. Refresh only its
        // clock signal on remount; workspace data comes from the normal sync.
        tickClock()
        updateClockScheduling()
    }

    func stopClock() {
        clockEnabled = false
        clockTask?.cancel()
        clockTask = nil
    }

    /// Updates exactly one signal; no source evaluation or workspace sync.
    func tickClock(now: Date = Date(), calendar: Calendar = .current) {
        guard let runtime, runtime.errorMessage == nil,
              runtime.activeDataKeys.contains("clock") else { return }
        runtime.updateData(key: "clock", value: SwiftValue.sidebarClock(now: now, calendar: calendar))
    }

    private func updateClockScheduling() {
        guard clockEnabled, let runtime, runtime.errorMessage == nil,
              runtime.activeDataKeys.contains("clock") else {
            clockTask?.cancel()
            clockTask = nil
            return
        }
        guard clockTask == nil else { return }
        let clock = clock
        clockTask = Task { @MainActor [weak self, clock] in
            while !Task.isCancelled {
                do { try await clock.sleep(for: .seconds(1)) }
                catch { return }
                self?.tickClock()
            }
        }
    }
}
