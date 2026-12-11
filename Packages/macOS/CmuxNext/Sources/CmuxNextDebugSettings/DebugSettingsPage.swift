public import AppKit
import CmuxNextCompat
public import CmuxNextControl
public import CmuxNextPages
public import CmuxNextSettings
public import CmuxNextSettingsWindow

extension PageDescriptor {
    /// Debug Settings (cmux-page://cmux.debug-settings/, DEV and NIGHTLY builds): every tunable of
    /// the registry, drawn from data. The page writes the pasteboard for its two exports.
    public static let debugSettings = PageDescriptor(
        id: "cmux.debug-settings", resource: "debug-settings", namespaces: namespaces,
        nativeOps: [PageNativeOp.clipboardWrite], ownsSearchField: true)

    /// The page's op prefixes: the tunables, and in a DEV build the dev knobs (`cmux.debug.knobs.*`).
    private static var namespaces: [String] {
        #if DEBUG
        ["cmux.debug.tunables.", DebugSettingsPageProvider.knobsPrefix]
        #else
        ["cmux.debug.tunables."]
        #endif
    }
}

/// The `cmux.debug.tunables.*` ops of the Debug Settings page, over the one ``DebugSettingsModel``
/// (the window, the tab and `debug.tunables` share it):
/// - `state`: ``DebugSettingsModel/pageState()`` (view state, sidebar, visible rows with controls);
/// - `view.set {query?, selection?}`: search and sidebar selection;
/// - `set {key, value}` (null resets) and `reset {key | section | all}`;
/// - `export {format: json | swift}`: the hand-off text (`{text}`); the page copies it;
/// - `hangs.reveal {path?}` and `hangs.copy {path}`: a recent hang file (``HangFileTunables``);
/// - stream `changed`: `{state}` after any change of the store, the view state, the theme or the
///   hang files.
///
/// A DEV build (a Debug compile) adds the dev knobs (``DevKnobsService``): the state's `devKnobs`, and
/// `cmux.debug.knobs.set {key, value}`, `.preset {preset}`, `.profile {action: fresh | default}` and
/// `.hud {open}`. The HUD's instance has `view: "hud"` in its state.
@MainActor
public final class DebugSettingsPageProvider: PageProvider {
    /// Which view of the page an instance serves: the full page, or the dev knobs HUD.
    public enum View: String, Sendable {
        case page, hud
    }

    public nonisolated static let knobsPrefix = "cmux.debug.knobs."
    private let model: DebugSettingsModel
    private let view: View
    #if DEBUG
    private weak var knobs: DevKnobsService?
    #endif
    /// The watchdog's hang files, listed in the state's `hangs`.
    private let hangs: HangEpisodeRecorder?
    private var listeners: [UUID: @MainActor (JSONValue) -> Void] = [:]
    /// The armed tracking of the page's state, nil while no page listens: one at a time (the page reads every setting and
    /// the composite tokens, so one write called a plain tracking's `onChange` twice and each call armed one more).
    private var pageTracking: CancellableTracking.Held?
    /// Follows ``HangEpisodeRecorder/changes()`` while a page listens.
    private var hangWatch: Task<Void, Never>?

    public init(model: DebugSettingsModel, hangs: HangEpisodeRecorder?) {
        self.model = model
        self.hangs = hangs
        self.view = .page
    }

    #if DEBUG
    /// A DEV build's page or HUD, with the dev knobs.
    public init(model: DebugSettingsModel, hangs: HangEpisodeRecorder?, view: View, knobs: DevKnobsService?) {
        self.model = model
        self.hangs = hangs
        self.view = view
        self.knobs = knobs
    }
    #endif

    /// Defense only: ends the hang watch of a provider released while a caller still listens
    /// with an `onEvent` that does not hold it. A page's router holds the provider through its
    /// `onEvent` (kept in ``listeners``), so a page's watch ends at unsubscribe, which closing the
    /// page's tab or window runs (``DebugSettingsService``), never here.
    nonisolated deinit { hangWatch?.cancel() }

    /// The model's page state with the recent hangs.
    private func state() -> JSONValue {
        guard case .object(var fields) = model.pageState() else { return model.pageState() }
        fields["hangs"] = HangFileTunables.pageJSON(hangs)
        #if DEBUG
        if let knobs { fields["devKnobs"] = knobs.pageJSON() }
        fields["view"] = .string(view.rawValue)
        #endif
        return .object(fields)
    }

    #if DEBUG
    /// `cmux.debug.knobs.*`, answered with the new state.
    private func callKnobs(_ op: String, _ fields: [String: JSONValue]) throws {
        guard let knobs else { throw PageError.unknownOp(op) }
        do {
            switch op {
            case "cmux.debug.knobs.set":
                guard let key = fields["key"]?.stringValue else { throw PageError.invalidParams("pass key") }
                try knobs.set(key: key, value: fields["value"])
            case "cmux.debug.knobs.preset":
                guard let preset = fields["preset"]?.stringValue else { throw PageError.invalidParams("pass preset") }
                try knobs.preset(preset)
            case "cmux.debug.knobs.profile":
                guard let action = fields["action"]?.stringValue, ["fresh", "default"].contains(action) else {
                    throw PageError.invalidParams("pass action: fresh or default")
                }
                try knobs.switchProfile(action)
            case "cmux.debug.knobs.hud":
                knobs.showHUD(fields["open"]?.boolValue ?? true)
            default:
                throw PageError.unknownOp(op)
            }
        } catch let error as PageError {
            throw error
        } catch DevKnobsError.badRequest(let why) {
            throw PageError.invalidParams(why)
        } catch {
            throw PageError.invalidParams("an unknown knob or preset, or a value that does not fit it")
        }
    }
    #endif

    public func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        let fields = params.objectValue ?? [:]
        switch op {
        case "cmux.debug.tunables.state":
            return state()
        case "cmux.debug.tunables.view.set":
            model.applyView(fields)
        case "cmux.debug.tunables.set":
            guard let key = fields["key"]?.stringValue, model.set(key: key, json: fields["value"]) else {
                throw PageError.invalidParams("unknown key or a value that does not fit it")
            }
        case "cmux.debug.tunables.reset":
            if fields["all"]?.boolValue == true {
                model.resetAll()
            } else if let id = fields["section"]?.stringValue, let section = model.sections.first(where: { $0.id == id }) {
                model.reset(section: section)
            } else if let key = fields["key"]?.stringValue, model.descriptors.contains(where: { $0.key == key }) {
                model.set(key: key, json: nil)
            } else {
                throw PageError.invalidParams("pass key, section or all")
            }
        case "cmux.debug.tunables.export":
            // nil pasteboard: the model sets its notice and returns the text; the page copies it.
            let text = fields["format"]?.stringValue == "swift" ? model.copySwift(to: nil) : model.copyJSON(to: nil)
            return ["text": .string(text)]
        case "cmux.debug.tunables.hangs.reveal":
            try HangFileTunables.reveal(hangs, path: fields["path"]?.stringValue)
        case "cmux.debug.tunables.hangs.copy":
            return try await HangFileTunables.text(hangs, path: fields["path"]?.stringValue)
        default:
            #if DEBUG
            guard op.hasPrefix(Self.knobsPrefix) else { throw PageError.unknownOp(op) }
            try callKnobs(op, fields) // the page and the HUD follow `knobs.revision` (watch()), so both show it
            #else
            throw PageError.unknownOp(op)
            #endif
        }
        return state()
    }

    public func subscribe(_ stream: String, filter: JSONValue, context: PageCallContext,
                   onEvent: @escaping @MainActor (JSONValue) -> Void) async throws -> PageSubscription {
        guard stream == "cmux.debug.tunables.changed" else { throw PageError.unknownOp(stream) }
        let id = UUID()
        listeners[id] = onEvent
        if pageTracking == nil { watch() }
        if hangWatch == nil, let changes = hangs?.changes() { // subscribed now: no later change is missed
            // task-owner: one change event per hang file change; the last listener leaving (the page closed) cancels it
            hangWatch = Task { @MainActor [weak self] in
                for await _ in changes { if let self { emit() } else { return } } // gone: the stream ends
            }
        }
        return PageSubscription { [weak self] in self?.unsubscribe(id) }
    }

    /// The last listener leaving stops following the hang files (the Observation watch ends at
    /// its next change, ``watch()``).
    private func unsubscribe(_ id: UUID) {
        listeners.removeValue(forKey: id)
        guard listeners.isEmpty, let hangWatch else { return }
        hangWatch.cancel()
        self.hangWatch = nil
    }

    /// Observation, re-armed after each change while a page listens; changes in one main-actor
    /// turn coalesce into one event.
    private func watch() {
        guard !listeners.isEmpty else {
            pageTracking = nil // its end cancels it
            return
        }
        pageTracking = CancellableTracking.track { [weak self] in
            self?.model.touchPageState()
            #if DEBUG
            _ = self?.knobs?.revision
            #endif
        } onChange: { [weak self] in
            // task-owner: one coalesced change event; the provider re-arms its observation there
            Task { @MainActor in self?.changed() }
        }.registration.held
    }

    private func changed() {
        emit()
        watch()
    }

    private func emit() {
        guard !listeners.isEmpty else { return }
        let event: JSONValue = ["state": state()]
        for listener in listeners.values { listener(event) }
    }
}
