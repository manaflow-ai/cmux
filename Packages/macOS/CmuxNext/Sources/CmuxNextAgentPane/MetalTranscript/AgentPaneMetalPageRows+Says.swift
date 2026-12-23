import CmuxMetalTranscriptCore
import Foundation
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

    /// A press in the page on row `id`'s `action` (`onMetalPress`).
    static func press(_ action: String, on id: String) -> String { says(["id": id, "action": action]) }

    private static func says(_ detail: some Encodable) -> String {
        let detail = (try? JSONEncoder().encode(detail)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return "window.dispatchEvent(new CustomEvent('\(event)', { detail: \(detail) }));"
    }
}

private nonisolated struct AskedEquation: Encodable { var tex: String, block: Bool? }
#endif
