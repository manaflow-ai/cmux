import AppKit
public import CmuxNextBrowserCore
public import CoreGraphics
public import Foundation

/// Measure (CMUX-2253), a sub-mode of design mode: rulers, guides and box numbers over the page, ⌥ for
/// distances, ⌥S to keep one, X for every box, ⌘C to copy the picked box for the agent, Escape back to
/// design mode. Started from design mode's dock (its ruler, or M).
///
/// The runtime (`BrowserMeasureRuntime.js`, Apache-2.0, its notice in THIRD_PARTY_LICENSES.md) runs in
/// cmux's isolated world beside design mode's, in a closed shadow root in the top layer, and posts
/// through design mode's handler (``BrowserDesignModeScript/channel``, and the same binding on
/// Chromium), each message with `type: "measure"`. Nothing of it is evaluated until the person turns
/// it on, and turning it off takes it all out.
public nonisolated struct BrowserMeasureScript: Sendable {
    /// What the page is told: on or off, the page zoom (Measure keeps its drawing one size on screen),
    /// the guides kept for the page, and the corner menu's choices.
    public struct State: Sendable, Equatable {
        public var on: Bool
        public var zoom: Double
        /// Each guide as `v:120` (a line down, 120 CSS pixels from the left) or `h:48.5` (a line across).
        public var guides: [String]
        public var columns = false
        public var grid = false
        public var rems = false

        public init(on: Bool, zoom: Double = 1, guides: [String] = []) {
            self.on = on
            self.zoom = zoom
            self.guides = guides
        }

        var json: String {
            let value: [String: Any] = ["on": on, "zoom": zoom, "guides": guides, "columns": columns, "grid": grid, "rems": rems]
            guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else { return "{\"on\":false}" }
            return String(decoding: data, as: UTF8.self)
        }
    }

    /// What the runtime said.
    public enum Message: Equatable, Sendable {
        /// Escape: Measure is done; design mode comes back.
        case off
        /// ⌘C on a picked box: Copy for Agent's card.
        case copy(BrowserDesignModeCard)
        /// A guide caught an edge or a middle: felt once, as the Mac's own guides are.
        case snap
        /// The page's guides changed: kept for the page.
        case guides([String])
        /// Something only the native dock reads (its rows, times, notes): nothing to do yet.
        case dock
    }

    /// Design mode's message that asks for Measure (its dock's ruler, or M).
    public static let requestType = "measure_requested"

    /// Turns Measure off and takes it all out; harmless when it is off.
    public static let offScript = "globalThis.__cmuxMeasureRun?.({ on: false });"

    private let resourceURL: URL?

    public init() {
        self.init(resourceURL: Bundle.module.url(forResource: "BrowserMeasureRuntime", withExtension: "js"))
    }

    init(resourceURL: URL?) { self.resourceURL = resourceURL }

    /// The runtime's source: a function of ``State``.
    /// - Throws: A Cocoa file error when the bundled resource is missing or unreadable.
    public func runtime() throws -> String {
        guard let resourceURL else { throw CocoaError(.fileNoSuchFile) }
        return try String(contentsOf: resourceURL, encoding: .utf8)
    }

    /// The script that installs the runtime once per document and tells it `state`.
    public func enableScript(_ state: State) throws -> String {
        "globalThis.__cmuxMeasureRun = globalThis.__cmuxMeasureRun || " + (try runtime())
            + ";\nglobalThis.__cmuxMeasureRun(\(state.json)); true"
    }

    /// Tells a running Measure `state`: a zoom, a cleared guide.
    public static func update(_ state: State) -> String {
        "globalThis.__cmuxMeasureRun?.(\(state.json)); true"
    }

    /// Whether `message` (design mode's) asks for Measure.
    public static func isRequest(_ message: Data) -> Bool {
        object(message)?["type"] as? String == requestType
    }

    /// `message` as Measure's, or nil when it is design mode's own. `pageURL` names the card's page.
    public static func message(_ message: Data, pageURL: URL?) -> Message? {
        guard let object = object(message), object["type"] as? String == "measure", let kind = object["k"] as? String else { return nil }
        switch kind {
        case "off": return .off
        case "snap": return .snap
        case "guides": return .guides((object["guides"] as? [String] ?? []).filter(isGuide))
        case "copy": return card(object, pageURL: pageURL).map(Message.copy) ?? .dock
        default: return .dock
        }
    }

    /// A guide as the page writes it: `v:` or `h:`, then a finite number.
    static func isGuide(_ text: String) -> Bool {
        let parts = text.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, parts[0] == "v" || parts[0] == "h", let at = Double(parts[1]) else { return false }
        return at.isFinite && abs(at) < 1_000_000
    }

    /// Copy for Agent's card: the measured box's text for the agent and its place for the chip's crop,
    /// under an id of its own per box and page (a design mode pick of the same element keeps its chip).
    static func card(_ object: [String: Any], pageURL: URL?) -> BrowserDesignModeCard? {
        guard let text = object["text"] as? String, !text.isEmpty, let path = object["path"] as? String else { return nil }
        let rect = object["rect"] as? [String: Any] ?? [:]
        func number(_ key: String) -> Double { (rect[key] as? NSNumber)?.doubleValue ?? 0 }
        let name = [object["name"] as? String, pageURL?.host()].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return BrowserDesignModeCard(id: "measure-" + BrowserDesignModeCard.id(selector: path, pageURL: pageURL), name: name, text: text,
                                     bounds: CGRect(x: number("x"), y: number("y"), width: number("w"), height: number("h")),
                                     viewportWidth: (object["viewport"] as? NSNumber)?.doubleValue ?? 0, selector: path)
    }

    private static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}

/// The guides Measure keeps per page while the app runs: its server and path, not its query or
/// fragment, so a reload or a hot update keeps them. Past ``limit`` pages, the one changed longest ago goes.
public nonisolated struct BrowserMeasureGuides: Sendable, Equatable {
    public static let limit = 200
    private var pages: [String: [String]] = [:]
    private var order: [String] = []

    public init() {}

    public func guides(for url: URL?) -> [String] {
        Self.key(url).flatMap { pages[$0] } ?? []
    }

    public mutating func keep(_ guides: [String], for url: URL?) {
        guard let key = Self.key(url) else { return }
        order.removeAll { $0 == key }
        guard !guides.isEmpty else { return pages[key] = nil }
        pages[key] = Array(guides.prefix(100))
        order.append(key)
        while order.count > Self.limit { pages[order.removeFirst()] = nil }
    }

    public static func key(_ url: URL?) -> String? {
        guard let url, let host = url.host()?.lowercased() else { return nil }
        let path = url.path().isEmpty ? "/" : url.path()
        return host + (url.port.map { ":\($0)" } ?? "") + path
    }
}

/// The app's side of Measure over design mode: starts it when design mode's dock asks, ends it on
/// Escape, keeps each page's guides while the app runs, and hands Copy for Agent's card on.
@MainActor
public final class BrowserMeasure {
    private var guides = BrowserMeasureGuides()

    public init() {}

    /// Handles `message` from `page` when it is Measure's or asks for Measure; false for design mode's own.
    /// - Parameters:
    ///   - overDesignMode: Whether design mode is on in the page; Measure starts only over it.
    ///   - give: Takes Copy for Agent's card where design mode's picks go.
    ///   - failed: Runs when the page refused Measure.
    public func handle(_ message: Data, from page: any BrowserTab, overDesignMode: Bool,
                       give: (BrowserDesignModeCard) -> Void, failed: @escaping @MainActor () -> Void) -> Bool {
        if BrowserMeasureScript.isRequest(message) {
            guard overDesignMode else { return true }
            let kept = guides.guides(for: page.state.url)
            Task { [weak page] in
                do { try await page?.startMeasure(guides: kept) } catch { failed() }
            }
            return true
        }
        guard let said = BrowserMeasureScript.message(message, pageURL: page.state.url) else { return false }
        switch said {
        case .off: Task { [weak page] in await page?.stopMeasure() }
        case .copy(let card): give(card)
        case .snap: NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        case .guides(let kept): guides.keep(kept, for: page.state.url)
        case .dock: break
        }
        return true
    }
}
