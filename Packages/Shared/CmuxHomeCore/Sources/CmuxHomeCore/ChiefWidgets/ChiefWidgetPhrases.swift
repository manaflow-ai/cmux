import Foundation

/// How a big button's detail line ("cmd-enter-steer · 6a2e569 · built 4 min ago") fits a narrow card without
/// breaking inside a phrase. The detail is phrases joined by " · "; a line break may come only between two
/// phrases, never inside one ("built 4 min" / "ago" read as nonsense on the iPhone, Chief widgets round 3).
///
/// ``layouts(_:maxLines:)`` lists every way to show the detail, best first: all phrases on one line, then on
/// two lines split as late as possible, then the same with the last phrases left out. A renderer shows the
/// first layout whose every line fits (SwiftUI's `ViewThatFits`, or a width measure on the Mac), each line
/// drawn on one line that never wraps. The last layout is the first phrase alone; it is the only one a
/// renderer may truncate, at its end.
public enum ChiefWidgetPhrases {
    public static let separator = " · "

    /// The detail's phrases, each with its inner spaces after a number made non-breaking ("4 min ago" keeps
    /// "4 min" together), so a phrase that must wrap (one long phrase on a very narrow card) still never
    /// leaves a number alone on its line.
    public static func phrases(_ detail: String) -> [String] {
        detail.components(separatedBy: separator)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map(gluingNumbers)
    }

    /// Every layout, best first. Each layout is its lines; each line is whole phrases joined by " · ".
    public static func layouts(_ detail: String, maxLines: Int = 2) -> [[String]] {
        let all = phrases(detail)
        guard !all.isEmpty else { return [] }
        var result: [[String]] = []
        var seen = Set<[String]>()
        func add(_ lines: [String]) { if seen.insert(lines).inserted { result.append(lines) } }
        for kept in stride(from: all.count, through: 1, by: -1) {
            let shown = Array(all.prefix(kept))
            add([shown.joined(separator: separator)])
            if maxLines >= 2, shown.count >= 2 {
                for split in stride(from: shown.count - 1, through: 1, by: -1) {
                    add([shown[..<split].joined(separator: separator), shown[split...].joined(separator: separator)])
                }
            }
        }
        return result
    }

    /// The first layout whose every line is at most `width` wide by `measure`; the last layout (the first
    /// phrase alone, to be truncated) when none fits. The Mac's renderer and the tests use it; SwiftUI's
    /// `ViewThatFits` makes the same pick from the same list.
    public static func pick(_ detail: String, maxLines: Int = 2, width: Double, measure: (String) -> Double) -> [String] {
        let candidates = layouts(detail, maxLines: maxLines)
        return candidates.first { $0.allSatisfy { measure($0) <= width } } ?? candidates.last ?? []
    }

    /// "built 4 min ago" → "built 4\u{00A0}min ago": the space after a word with a digit (or a currency sign)
    /// does not break.
    static func gluingNumbers(_ phrase: String) -> String {
        let words = phrase.split(separator: " ", omittingEmptySubsequences: false)
        guard words.count > 1 else { return phrase }
        var out = String(words[0])
        for index in 1..<words.count {
            let previous = words[index - 1]
            let glue = previous.contains { $0.isNumber || $0 == "$" || $0 == "€" || $0 == "£" }
            out += (glue ? "\u{00A0}" : " ") + words[index]
        }
        return out
    }
}
