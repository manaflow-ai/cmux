import Foundation

/// Words made of a reading, kept until the reading or the app's language changes: the pane rebuilds its rows far more often.
final class ClassicCloudWording<Reading: Equatable, Words> {
    private var kept: (reading: Reading, bundle: Bundle, words: Words)?

    nonisolated deinit {} // an isolated deinit of a generic class crashes the Release compile

    /// The words of `reading` in the strings of `bundle`. Reading ``Foundation/Bundle/localizedModule`` is observed, so a pane
    /// that asked runs again when the language or its pack changes, and finds another bundle here.
    func words(of reading: Reading, in bundle: Bundle = .localizedModule, _ make: (Reading) -> Words) -> Words {
        if let kept, kept.reading == reading, kept.bundle === bundle { return kept.words }
        let words = make(reading)
        kept = (reading, bundle, words)
        return words
    }
}
