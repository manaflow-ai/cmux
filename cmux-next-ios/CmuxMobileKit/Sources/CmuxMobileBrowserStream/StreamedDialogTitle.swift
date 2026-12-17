import Foundation

/// A page dialog's title is the page's origin ("https://events.example.test"). The system alert
/// hyphenates a long word to fit, so a German phone at a large text size read "events.examp-le.test",
/// a hyphen the address does not have (real hosts have hyphens, so it misleads). A word joiner between
/// two letters forbids that break, and a zero-width space after the address's own "/", ".", ":" or "-"
/// gives a line a place to end there instead.
enum StreamedDialogTitle {
    static let breaks: Set<Character> = ["/", ".", ":", "-", "@", "?", "&", "=", "#", "_", " "]

    static func unhyphenated(_ title: String) -> String {
        var out = ""
        var previous: Character?
        for character in title {
            if let previous, !breaks.contains(previous), !breaks.contains(character) { out.append("\u{2060}") }
            // After the address's own mark, a zero-width space: Unicode line breaking allows no break
            // between "." and a letter ("example.test" is one unit, like "3.14"), so without it the
            // joined host could only break by force, mid-word ("events.example.t" / "est").
            if let previous, breaks.contains(previous), previous != " ", !breaks.contains(character) { out.append("\u{200B}") }
            out.append(character)
            previous = character
        }
        return out
    }
}
