import CmuxNextDesign
import Foundation

/// The name and color New Browser Profile gives a profile (palette, menu, CLI, the New Tab page's
/// Open in New Profile). "Profile N" numbers from one past the profiles there are, but a count
/// alone repeats a name: after a delete ("Profile 3" is still there when the count drops back to 2),
/// and while creates sent to the home daemon have not reached the record mirror yet (three quick
/// clicks all saw the same count and made three "Profile 3"). So it takes the first number no
/// profile uses, and reserves each name it gives until that profile's record shows.
public nonisolated struct BrowserProfileNewNames: Sendable {
    private var reserved: Set<String> = []

    public init() {}

    /// `name` trimmed, else the next free `numbered(n)`; `color`, else the palette color that looks
    /// the most unlike `existing`'s (``GroupColor/automatic(after:)``).
    public mutating func defaults(name: String?, color: String?, existing: [BrowserProfileRecord],
                                  numbered: (Int) -> String) -> (name: String, color: String?) {
        let color = color ?? GroupColor.automatic(after: existing.compactMap(\.color)).rawValue
        if let given = name?.trimmingCharacters(in: .whitespacesAndNewlines), !given.isEmpty { return (given, color) }
        let names = existing.map(\.name)
        // A reservation ends once its record shows; one whose create failed only skips a number.
        reserved.subtract(names)
        let next = Self.nextFreeName(taken: names + reserved, from: existing.count + 1, name: numbered)
        reserved.insert(next)
        return (next, color)
    }

    /// The first `name(n)` for n = `start`, `start + 1`, … that no name in `taken` already is,
    /// compared case- and width-insensitively, as a person reads them.
    public static func nextFreeName(taken: some Sequence<String>, from start: Int, name: (Int) -> String) -> String {
        func folded(_ text: String) -> String {
            text.trimmingCharacters(in: .whitespacesAndNewlines).folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
        }
        let used = Set(taken.map(folded))
        var number = max(start, 1)
        while used.contains(folded(name(number))) { number += 1 }
        return name(number)
    }
}
