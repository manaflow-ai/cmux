import AppKit
import CmuxNextCompat
public import CmuxNextDesign
public import CmuxNextSettings
public import Observation

/// The user's sidebar customization from the app platform (cx-swovq.1, cx-swovq.2; Lawrence
/// 2026-10-14: the app platform is the engine). The app that implements `cmux.hovercard/1` draws
/// the hover card of the row it gets as `ctx.target`; the one that implements
/// `cmux.sidebar.rows/1` decorates rows. The user's own folder app (`local/customize`) wins over
/// any other. Scripts run in the daemon's sandboxed app host; this only mounts and hosts.
@MainActor
@Observable
public final class SidebarCustomizationService: SidebarCustomization {
    // Nonisolated: ``AppMountSurface`` resolves the hover card by the same app and interface.
    nonisolated static let hoverCardInterface = "cmux.hovercard/1"
    static let rowsInterface = "cmux.sidebar.rows/1"
    nonisolated static let userApp = "local/customize"

    @ObservationIgnored private let client: AppsClient
    @ObservationIgnored private let isPresented: (String) -> Bool
    /// Each decorated row's overrides; the sidebar bridge reads it inside its row observation.
    public private(set) var rowDecorations: [String: SidebarRowDecoration] = [:]
    @ObservationIgnored public var onRowDecorationsChange: (() -> Void)?
    @ObservationIgnored private var rowsMount: AppMount?
    @ObservationIgnored private var rowsKey: String?
    @ObservationIgnored private var appsWatch: Task<Void, Never>?
    @ObservationIgnored private var sceneWatch: Task<Void, Never>?
    @ObservationIgnored private var lookGlyphWatch: Task<Void, Never>?

    /// - Parameter lookGlyph: reads `agentPane.display.thinking.glyph` from the settings, for rows
    ///   whose `indicator` is `"glyph"` (``followLookGlyph(_:)``).
    public init(client: AppsClient, lookGlyph: (@MainActor @Sendable () -> JSONValue?)? = nil, isPresented: @escaping (String) -> Bool) {
        self.client = client
        self.isPresented = isPresented
        // A row's particles glyph plays in the native player (SidebarRowChoreographyView).
        StatusIndicatorAppearance.shared.glyphPlayer = { SidebarRowChoreographyView() }
        if let lookGlyph { followLookGlyph { lookGlyph().flatMap { ThinkingGlyphSetting.accepts($0) ? $0.compactText : nil } } }
        // task-owner: the service lives as long as the app; one watch of which app decorates rows.
        appsWatch = Task { [weak self] in
            // A trigger: the same key remounts after a failed render (a fixed script keeps its version).
            for await key in ObservationStream({ [weak self] in ObservationTrigger(self?.implementationKey(Self.rowsInterface)) }) {
                self?.mountRows(key.value)
            }
        }
    }

    /// The user's own app (`local/customize`) when it implements `interface`. Only it may redraw
    /// the card (it gets the card's fields with no scope) or restyle rows (a badge reads like a
    /// status): another installed app cannot.
    func implementation(_ interface: String) -> (app: String, implementation: AppImplementation)? {
        guard let app = client.app(Self.userApp), isPresented(app.id),
              let found = app.manifest.sceneImplementation(interface: interface) else { return nil }
        return (app.id, found)
    }

    /// `app#implementation@version`: a new version remounts (a reloaded script).
    private func implementationKey(_ interface: String) -> String? {
        guard let (app, found) = implementation(interface) else { return nil }
        return "\(app)#\(found.id)@\(client.app(app)?.manifest.version ?? "")"
    }

    public func hoverCard(forWorkspace id: String, card: SidebarCardFacts) -> (any SidebarCustomContent)? {
        guard let (app, found) = implementation(Self.hoverCardInterface) else { return nil }
        let target: AppJSON = .object(["kind": .string("workspace"), "id": .string(id)])
        let mount = client.mount(app, implementation: found, surface: "hoverCard", context: ["target": target, "card": Self.json(card)])
        return AppHoverCardContent(mount: mount, client: client)
    }

    /// `ctx.card`: {title, status, statusSinceMs, age, facts: [{kind, text, sinceMs}]}.
    static func json(_ card: SidebarCardFacts) -> AppJSON {
        func optional(_ text: String?) -> AppJSON { text.map(AppJSON.string) ?? .null }
        func number(_ value: Double?) -> AppJSON { value.map(AppJSON.number) ?? .null }
        return .object([
            "title": .string(card.title), "status": optional(card.status), "statusSinceMs": number(card.statusSinceMs),
            "age": optional(card.age),
            "facts": .array(card.facts.map { .object(["kind": .string($0.kind), "text": .string($0.text), "sinceMs": number($0.sinceMs)]) }),
        ])
    }

    private func mountRows(_ key: String?) {
        // The same key remounts after a failed render: a fixed script keeps its version.
        var failed = false
        if case .failed? = rowsMount?.model.status { failed = true }
        guard key != rowsKey || failed else { return }
        rowsKey = key
        sceneWatch?.cancel()
        if let rowsMount { client.unmount(rowsMount) }
        rowsMount = nil
        guard key != nil, let (app, found) = implementation(Self.rowsInterface) else {
            setDecorations([:])
            return
        }
        let mount = client.mount(app, implementation: found, surface: "sidebarRows")
        rowsMount = mount
        let model = mount.model
        // task-owner: one watch per rows mount, cancelled when it remounts.
        sceneWatch = Task { [weak self] in
            for await scene in ObservationStream({ model.scene }) {
                // Off the main actor: a decorated row's glyph re-encodes its choreography (up to 32 KiB) on every
                // scene change, per row; the cmux#59531 sidebar hang was this shape of work on the main thread.
                let next = await Self.decorationsOffMain(scene)
                self?.setDecorations(next)
            }
        }
    }

    private func setDecorations(_ next: [String: SidebarRowDecoration]) {
        guard next != rowDecorations else { return }
        rowDecorations = next
        onRowDecorationsChange?()
    }

    /// The look's thinking glyph (`agentPane.display.thinking.glyph`) as compact JSON, for rows whose
    /// `indicator` is `"glyph"`; the app's settings set it. A new glyph (a look tried on, a
    /// `cmux settings set`) reaches the rows that play it at once: the indicators look again.
    func followLookGlyph(_ read: @escaping @MainActor @Sendable () -> String?) {
        StatusIndicatorAppearance.shared.lookGlyph = read
        lookGlyphWatch?.cancel()
        // task-owner: one watch of the look's glyph for the service's life, replaced when followed again.
        lookGlyphWatch = Task {
            var last: String?
            var first = true
            for await text in ObservationStream({ read() }) {
                defer { (last, first) = (text, false) }
                guard !first, text != last else { continue }
                StatusIndicatorAppearance.shared.resync()
            }
        }
    }

    /// Every `Group` node naming its row by `row` (the id) or `title`, read as a decoration (later nodes win).
    /// `title` is read too: a rows view that names rows by title (the documented example, the example
    /// looks) decorated nothing while only `row` was read.
<<<<<<< Updated upstream
    nonisolated static func decorations(_ scene: AppScene) -> [String: SidebarRowDecoration] {
=======
    static func decorations(_ scene: AppScene) -> [String: SidebarRowDecoration] {
>>>>>>> Stashed changes
        var out: [String: SidebarRowDecoration] = [:]
        for node in scene.nodes.values where node.type == .group {
            var props: [String: String] = [:]
            for key in ["row", "title", "icon", "weight", "indicator", "badge"] { props[key] = node.string(key) }
            if let (id, decoration) = SidebarRowDecoration.parse(props, glyph: glyph(node.props["indicator"])) { out[id] = decoration }
        }
        return out
    }

    /// The `indicator` prop as a particles glyph: `"glyph"` (the look's thinking glyph),
    /// `{choreography: "glyph", trigger?}` (the same, with a trigger), or `{choreography: <a
    /// cmux.particles/1 document>, trigger?}`, which the app host's validator checked with the scene
    /// (a refused one arrives as null and plays nothing). Nil for anything else.
<<<<<<< Updated upstream
    nonisolated static func glyph(_ indicator: AppJSON?) -> SidebarRowGlyph? {
=======
    static func glyph(_ indicator: AppJSON?) -> SidebarRowGlyph? {
>>>>>>> Stashed changes
        if indicator?.stringValue == "glyph" { return SidebarRowGlyph() }
        guard let members = indicator?.objectValue, let choreography = members["choreography"] else { return nil }
        let trigger = members["trigger"]?.stringValue.flatMap { $0.isEmpty ? nil : String($0.prefix(32)) }
        if choreography.stringValue == "glyph" { return SidebarRowGlyph(trigger: trigger) }
        guard choreography.objectValue != nil, let text = compactText(choreography) else { return nil }
        return SidebarRowGlyph(document: text, trigger: trigger)
    }

<<<<<<< Updated upstream
    /// `decorations(_:)` on the cooperative pool, so a scene change never encodes rows on the main actor.
    @concurrent nonisolated static func decorationsOffMain(_ scene: AppScene) async -> [String: SidebarRowDecoration] {
        decorations(scene)
    }

    nonisolated private static func compactText(_ value: AppJSON) -> String? {
        let encoder = JSONEncoder()
        // The order is read: equal documents must give equal text for SidebarRowGlyph's Equatable.
=======
    private static func compactText(_ value: AppJSON) -> String? {
        // main-actor-ok: one choreography the app host already validated (at most 16 particles,
        // MAX_DOCUMENT_BYTES 32 KiB).
        let encoder = JSONEncoder()
        // main-actor-ok: the order is read: equal documents must give equal text for SidebarRowGlyph's Equatable.
>>>>>>> Stashed changes
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(value)).flatMap { String(data: $0, encoding: .utf8) }
    }
}

/// One mounted custom hover card: the scene's hosting view, ready once its first scene arrives,
/// failed with the host's reason.
@MainActor
final class AppHoverCardContent: SidebarCustomContent {
    private let mount: AppMount
    private weak var client: AppsClient?
    let view: NSView
    var onChange: (() -> Void)?
    private var watch: Task<Void, Never>?

    init(mount: AppMount, client: AppsClient) {
        self.mount = mount
        self.client = client
        view = mount.makeView()
        let model = mount.model
        // task-owner: lives while the card shows; release() cancels it.
        watch = Task { [weak self] in
            for await _ in ObservationStream({ (model.status, model.scene) }) {
                self?.onChange?()
            }
        }
    }

    var isReady: Bool { mount.model.status == .ready }

    /// The script failed to load or render; a disconnect is not a failure (it reconnects by itself).
    var hasFailed: Bool {
        if case .failed = mount.model.status { return true }
        return false
    }

    /// Why the card did not draw, in plain words: a script error's place and message (`Line 2,
    /// column 12: expecting ';'`), else what failed (AppFailureCopy); a disconnected reason as it is.
    var errorText: String? {
        switch mount.model.status {
        case .failed(let reason):
            let copy = AppFailureCopy(reason: reason)
            return copy.location ?? copy.title
        case .disconnected(let reason): return reason
        case .loading, .ready: return nil
        }
    }

    func preferredHeight(width: CGFloat) -> CGFloat {
        (view as? AppSceneHostingView)?.preferredHeight(width: width) ?? view.fittingSize.height
    }

    func release() {
        watch?.cancel()
        watch = nil
        client?.unmount(mount)
    }
}
