#if canImport(SwiftUI) && os(iOS) && DEBUG
import SwiftUI

/// DEBUG launch arguments for Agent Widgets' screenshots and demos (verify/agent-widgets.md):
///
///   -cmux-mobile-widgets-reset YES             no saved widgets at launch (UI tests)
///   -cmux-mobile-widgets-seed YES              every starter saved as a widget (the extension sees them)
///   -cmux-mobile-widgets-matrix STARTER        one starter at every size, full screen
///   -cmux-mobile-widgets-matrix-part home|lock which half of the matrix
///   -cmux-mobile-widgets-matrix-data empty     the matrix on an empty snapshot (signed out, no Mac)
///   -cmux-mobile-widgets-studio TEXT           the creation chat, TEXT sent at once
///   -cmux-mobile-widgets-demo YES              the creation chat driving itself, for a recording
enum WidgetDebugLaunch {
    static var defaults: UserDefaults { .standard }

    static var seed: Bool { defaults.bool(forKey: "cmux-mobile-widgets-seed") }
    static var reset: Bool { defaults.bool(forKey: "cmux-mobile-widgets-reset") }
    static var matrix: String? { defaults.string(forKey: "cmux-mobile-widgets-matrix") }
    static var matrixPart: String { defaults.string(forKey: "cmux-mobile-widgets-matrix-part") ?? "home" }
    static var matrixEmpty: Bool { defaults.string(forKey: "cmux-mobile-widgets-matrix-data") == "empty" }
    static var studio: String? { defaults.string(forKey: "cmux-mobile-widgets-studio") }
    static var demo: Bool { defaults.bool(forKey: "cmux-mobile-widgets-demo") }

    /// A starter, or `error`: a script that throws, for the error card at every size.
    static func matrixStarter(id: String) -> WidgetStarters.Starter? {
        if id == "error" {
            return WidgetStarters.Starter(
                id: "error", name: "Broken widget", prompt: "", symbol: "exclamationmark.triangle",
                source: "function render(ctx) { var agents = cmux.agents(); return ui.text(agents[0].lastMesage.trim()); }"
            )
        }
        return WidgetStarters.starter(id: id)
    }
}

extension AgentWidgetsHost {
    /// A recorded demo or a studio screenshot launches without a signed-in Chief: it writes with
    /// the canned demo author instead.
    public var launchedForDemo: Bool { WidgetDebugLaunch.demo || WidgetDebugLaunch.studio != nil }

    /// `-cmux-mobile-widgets-seed YES`: saves every starter once, so the gallery and the widget
    /// extension have widgets to show.
    public func seedStartersIfAsked() {
        if WidgetDebugLaunch.reset, !didReset {
            didReset = true
            for spec in store.specs() { store.delete(id: spec.id) }
        }
        guard WidgetDebugLaunch.seed, store.specs().isEmpty else { return }
        let base = Date()
        for (index, starter) in WidgetStarters.all.enumerated() {
            var spec = starter.spec(id: "seed-\(starter.id)", now: base.addingTimeInterval(Double(index)))
            if starter.id == "scoreboard" { spec.state = .object(["wins": .number(7), "losses": .number(3)]) }
            store.save(spec)
        }
        reloadWidgets()
    }
}

/// One widget at every size: the Home Screen sizes or the Lock Screen ones.
struct AgentWidgetMatrixView: View {
    let starter: WidgetStarters.Starter
    let snapshot: CmuxWidgetSnapshot
    let part: String
    @State private var spec: AgentWidgetSpec

    init(starter: WidgetStarters.Starter, snapshot: CmuxWidgetSnapshot, part: String) {
        self.starter = starter
        self.snapshot = snapshot
        self.part = part
        var spec = starter.spec(id: "matrix-\(starter.id)")
        if starter.id == "scoreboard" { spec.state = .object(["wins": .number(7), "losses": .number(3)]) }
        _spec = State(initialValue: spec)
    }

    var body: some View {
        ZStack {
            WidgetWallpaper().ignoresSafeArea()
            VStack(spacing: 18) {
                VStack(spacing: 2) {
                    Label(starter.name, systemImage: starter.symbol)
                        .font(.headline)
                    Text(snapshot.connected ? "cmux data" : "Empty: no Mac, no data")
                        .font(.caption)
                        .opacity(0.8)
                }
                .foregroundStyle(.white)
                if part == "lock" {
                    AgentWidgetLockScreenPreview(spec: spec, snapshot: snapshot)
                    HStack(spacing: 14) {
                        AgentWidgetPreview(spec: spec, family: .circular, snapshot: snapshot)
                        AgentWidgetPreview(spec: spec, family: .rectangular, snapshot: snapshot)
                    }
                    .padding(14)
                    .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .environment(\.colorScheme, .dark)
                } else {
                    VStack(spacing: 16) {
                        AgentWidgetPreview(spec: spec, family: .small, snapshot: snapshot, onAction: perform)
                        AgentWidgetPreview(spec: spec, family: .medium, snapshot: snapshot, onAction: perform)
                        AgentWidgetPreview(spec: spec, family: .large, snapshot: snapshot, onAction: perform)
                    }
                    .scaleEffect(0.9)
                    .frame(height: (170 + 170 + 382 + 32) * 0.9)
                    .shadow(color: .black.opacity(0.2), radius: 12, y: 5)
                }
                Spacer(minLength: 0)
            }
            .padding(.top, 8)
            .padding(.horizontal, 16)
        }
        .accessibilityIdentifier("widgets.matrix")
    }

    private func perform(_ action: String, _ value: String?) {
        if case .success(let state) = WidgetRuntime.perform(action: action, value: value, spec: spec, snapshot: snapshot, context: .init(family: .large)) {
            spec.state = state
        }
    }
}

/// `-cmux-mobile-widgets-demo YES`: the creation chat types a request, waits for the agent,
/// steps through every size, taps the scoreboard, asks for a change and adds the widget.
@MainActor
enum WidgetStudioDemo {
    static func run(model: WidgetStudioModel, type: @escaping @MainActor (String) -> Void, send: @escaping @MainActor (String) -> Void, add: @escaping @MainActor () -> Void) async {
        func pause(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) } // A demo's pacing, for the recording.
        await pause(1.2)
        let request = "Make me a retro scoreboard widget to track my pickleball wins and losses"
        var typed = ""
        for character in request {
            typed.append(character)
            type(typed)
            await pause(0.02)
        }
        await pause(0.4)
        // The request itself, not the composer's text read back: a long-running task reading the
        // view's state saw it empty, so nothing was sent.
        send(request)
        while model.isWriting || model.draft == nil { await pause(0.2) }
        await pause(1.4)
        for _ in 0..<3 { model.perform(action: "wins.plus", value: nil); await pause(0.4) }
        model.perform(action: "losses.plus", value: nil)
        await pause(1.0)
        for family in [AgentWidgetFamily.medium, .large, .rectangular, .small] {
            model.family = family
            await pause(1.2)
        }
        await pause(0.6)
        add()
    }
}
#endif
