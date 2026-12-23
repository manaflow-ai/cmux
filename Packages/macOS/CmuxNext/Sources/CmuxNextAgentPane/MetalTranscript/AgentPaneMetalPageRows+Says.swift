import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import CmuxNextSettings
#if DEBUG || CMUX_BENCH_HOOKS

/// What the app says to the page about its rows, as the script that says it (webviews metalRows/asked.ts).
extension AgentPaneMetalPageRows {
    /// Asks for the colours of `code` (metalRows/ink.ts).
    static func asks(for code: [AgentPaneMetalPageInkless.Place]) -> String { says(["ink": code.map { ["id": $0.id, "at": $0.at] }]) }

    /// Asks for the pictures `ids` that prompts were sent with.
    static func asks(for ids: [String]) -> String { says(["pics": ids]) }

    /// Asks for `equations`, typeset (metalRows/math.ts).
    static func asks(for equations: [Equation]) -> String {
        says(["math": equations.map { AskedEquation(tex: $0.tex, block: $0.block ? true : nil) }])
    }

    /// The reader is on the transcript's row `id`: Find starts there (`appFindAnchor`).
    static func at(_ id: String) -> String { says(["reader": id]) }

    /// Where the view is, by a row of the transcript: the page's own goes there (`useAppReader`).
    static func at(_ place: RowPlace) -> String { says(Top(top: place.row, within: place.within)) }

    /// A press in the page on row `id`'s `action` (`onMetalPress`).
    static func press(_ action: String, on id: String) -> String { says(["id": id, "action": action]) }

    /// The same for a button that opens a menu: `from` is where it is, which the page may not have on its screen.
    static func press(_ action: String, on id: String, from: [Double]?) -> String {
        guard let from else { return press(action, on: id) }
        return says(Pressed(id: id, action: action, from: from))
    }

    /// Sends the page the press on the control `action` of row `id`, by its own name for it.
    func send(_ name: String, for action: String, on id: String, from: [Double]? = nil, to pane: AgentPaneView?) {
        sent[[id, name]] = action
        pane?.evaluateScript(Self.press(name, on: id, from: from))
    }

    /// The page's word that the clipboard took what a press on one of its buttons copies (`{id, action, word}`): the button says so.
    func copied(_ said: JSONValue) {
        guard let id = said["id"]?.stringValue, let name = said["action"]?.stringValue, let action = sent[[id, name]] else { return }
        side?.view.did(action, ofItem: id, saying: said["word"]?.stringValue ?? "Copied")
    }

    /// Where the control pressed last is, for a menu to open there.
    func controlOnPage(_ pane: AgentPaneView) -> [Double]? {
        side.flatMap { side in side.view.controlFrame.map { Self.onPage($0, of: side.view, in: pane) } }
    }

    /// `rect` of the transcript in the pixels of the page under it: x, y, width and height.
    static func onPage(_ rect: CGRect, of view: MetalTranscriptNSView, in pane: AgentPaneView) -> [Double] {
        let page = pane.page?.frame ?? pane.webView.frame
        let at = AgentPaneView.sessionInfoPageRect(pane.convert(view.inView(rect), from: view), bounds: page, flipped: pane.isFlipped, zoom: view.zoom)
        return [at.minX, at.minY, at.width, at.height].map { (Double($0) * 100).rounded() / 100 }
    }

    static func says(_ detail: some Encodable) -> String {
        let detail = (try? JSONEncoder().encode(detail)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return "window.dispatchEvent(new CustomEvent('\(event)', { detail: \(detail) }));"
    }
}

private nonisolated struct Pressed: Encodable { var id: String, action: String, from: [Double] }
private nonisolated struct Top: Encodable { var top: String, within: Double }
private nonisolated struct AskedEquation: Encodable { var tex: String, block: Bool? }
#endif
