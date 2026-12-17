import Foundation

/// A page dialog's title is the page's origin ("https://events.example.test"). The system alert
/// hyphenates a long word to fit, so a German phone at a large text size read "events.examp-le.test",
/// a hyphen the address does not have (real hosts have hyphens, so it misleads). A word joiner between
/// two letters forbids that break; a line still ends after the address's own "/", ".", ":" or "-".
enum StreamedDialogTitle {
    static let breaks: Set<Character> = ["/", ".", ":", "-", "@", "?", "&", "=", "#", "_", " "]

    static func unhyphenated(_ title: String) -> String {
        var out = ""
        var previous: Character?
        for character in title {
            if let previous, !breaks.contains(previous), !breaks.contains(character) { out.append("\u{2060}") }
            out.append(character)
            previous = character
        }
        return out
    }
}
