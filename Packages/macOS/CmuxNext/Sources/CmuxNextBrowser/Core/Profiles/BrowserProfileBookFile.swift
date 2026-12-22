public import Foundation
import os

/// Reads and writes the browser profile book as JSON, off the main thread.
/// A missing or unreadable file loads a fresh book (only the default
/// profile); writes are atomic.
public actor BrowserProfileBookFile {
    public let url: URL
    private let classicProfiles: @Sendable () -> Data?

    /// `classicProfiles` reads classic cmux's saved profile list: this app's own defaults, since
    /// classic's data stores are in the same bundle id's folder.
    public init(url: URL, classicProfiles: @escaping @Sendable () -> Data? = {
        UserDefaults.standard.data(forKey: ClassicBrowserProfileList.defaultsKey)
    }) {
        self.url = url
        self.classicProfiles = classicProfiles
    }

    /// The saved book with classic cmux's profiles taken in (`BrowserProfileBook.mergeClassic`),
    /// saved before anything uses it.
    public func load() -> BrowserProfileBook {
        var book = BrowserProfileBook()
        // concurrency-allow: actor-isolated; runs on the actor's executor, never the main thread.
        if let data = try? Data(contentsOf: url) {
            // A damaged file is left as it is: it may name profiles deleted here.
            guard let saved = try? JSONDecoder().decode(BrowserProfileBook.self, from: data) else { return book }
            book = saved
        }
        let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "browser-profiles")
        let classic = ClassicBrowserProfileList(data: classicProfiles()), saved = book
        if classic.unreadable > 0 { logger.error("classic browser profiles: \(classic.unreadable) unreadable, retried at the next launch") }
        book.mergeClassic(classic)
        guard book != saved else { return book }
        do { try save(book) } catch {
            logger.error("save classic browser profiles: \(String(describing: error), privacy: .public)")
        }
        return book
    }

    public func save(_ book: BrowserProfileBook) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(book).write(to: url, options: .atomic)
    }
}
