public import Foundation

/// The names a tab with no title of its own reads ("Terminal", "New Tab", "Agent"), looked up once per title pass
/// (the App's `TabTitleResolver`: one pass names every tab of the session, and each lookup is a bundle string read),
/// and again when the app's language changes. Each read still reads the language bundle, as a lookup does, so a
/// title made under observation follows a language change.
@MainActor
public final class TabTitleWords {
    public nonisolated enum Word: Hashable, Sendable { case terminal, browser, agent }

    /// The bundle of the app's language now (`Bundle.inAppLanguage`); another bundle means another language.
    private let language: @MainActor () -> Bundle
    private let look: @MainActor (Word) -> String
    private var looked: (language: ObjectIdentifier, words: [Word: String])?

    public init(language: @escaping @MainActor () -> Bundle, look: @escaping @MainActor (Word) -> String) {
        self.language = language
        self.look = look
    }

    public func callAsFunction(_ word: Word) -> String {
        let now = ObjectIdentifier(language())
        if looked?.language != now { looked = (now, [:]) }
        if let text = looked?.words[word] { return text }
        let text = look(word)
        looked?.words[word] = text
        return text
    }
}
