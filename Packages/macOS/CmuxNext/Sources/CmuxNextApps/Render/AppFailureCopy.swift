import Foundation

/// What a failed app mount says, in plain words (Lawrence 2026-11-07: "we need better error messages
/// in the chat ui itself", on `init: main: Error: expecting ';' at eval_script:2:12`).
///
/// The supervisor's reason is the app host's own text: the phase it failed in (`init:`, `main:`), the
/// engine's error name and message, and the place: `main.js:LINE:COLUMN` (an older host says
/// `eval_script:LINE:COLUMN`). A row says what happened
/// (``title``) and, for a script error, where and why (``location``); the raw reason stays whole in
/// ``detail`` for Details and Copy Error.
nonisolated struct AppFailureCopy: Equatable, Sendable {
    /// The row's first line.
    let title: String
    /// `main.js · Line 2, column 12: expecting ';'` for a script error that names its place; nil otherwise.
    let location: String?
    /// The place alone, as the host wrote it (`main.js:2:12`), for a one-line marker; nil when the reason names none.
    let place: String?
    /// The reason exactly as the supervisor sent it.
    let detail: String

    private nonisolated static let namedErrorRegex = try? NSRegularExpression(pattern: #"^(?:[A-Z][A-Za-z]*)?(?:Error|Exception):\s*"#)
    private nonisolated static let locationRegex = try? NSRegularExpression(
        pattern: #"\s*\(?\s*\bat\s+(?:(?:<[^>]*>|[\w$.]+)\s+)?\(?([\w./-]+\.(?:js|mjs|cjs)|eval_script):(\d+):(\d+)\)?"#
    )
    private nonisolated static let phasePrefixRegex = try? NSRegularExpression(pattern: #"^(?:init|main|runtime|mount|render):\s*"#)

    /// - Parameter reason: The mount's failure reason (``AppSceneModel/Status/failed(_:)``).
    init(reason: String) {
        detail = reason
        let text = Self.strippingPhases(reason)
        let full = NSRange(text.startIndex..., in: text)
        let namedRange = Self.namedErrorRegex?.firstMatch(in: text, range: full).flatMap { Range($0.range, in: text) }
        let atMatch = Self.locationRegex?.firstMatch(in: text, range: full)
        if text.hasPrefix("app.limit:") {
            title = AppsStrings.failureTooLarge
            location = nil
            place = nil
        } else if text == "no such app" || text.hasPrefix("no such app:")
                    || text.hasPrefix("no such app/") || text.hasPrefix("apps.unknown") {
            // The supervisor holds no app by this id (a local app whose folder is gone, a renamed id):
            // say so, not the supervisor's own words.
            title = AppsStrings.failureNotInstalled
            location = nil
            place = nil
        } else if let atMatch,
                  let atRange = Range(atMatch.range, in: text),
                  let fileRange = Range(atMatch.range(at: 1), in: text),
                  let lineRange = Range(atMatch.range(at: 2), in: text),
                  let columnRange = Range(atMatch.range(at: 3), in: text) {
            title = AppsStrings.failureScript
            // `named` and `at` both take the spaces between them, so an empty message ("Error: at
            // eval_script:1:1") can put the name's end past the place's start: clamp, never a reversed range.
            let start = min(namedRange?.upperBound ?? text.startIndex, atRange.lowerBound)
            let message = text[start..<atRange.lowerBound].trimmingCharacters(in: .whitespaces)
            let fileToken = text[fileRange]
            let file = fileToken == "eval_script" ? nil : String(fileToken)
            let line = String(text[lineRange])
            let column = String(text[columnRange])
            location = AppsStrings.failureScriptAt(file: file, line: line, column: column, message: message)
            place = "\(fileToken):\(line):\(column)"
        } else if let namedRange {
            // A JS error with no place (`ReferenceError: x is not defined`): its message is the line.
            title = AppsStrings.failureScript
            location = String(text[namedRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            place = nil
        } else {
            title = AppsStrings.failureGeneric
            location = nil
            place = nil
        }
    }

    /// The reason without the host's phase prefixes (`init: main: `).
    private static func strippingPhases(_ reason: String) -> String {
        var text = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        while let match = Self.phasePrefixRegex?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) {
            text.removeSubrange(range)
        }
        return text
    }
}
