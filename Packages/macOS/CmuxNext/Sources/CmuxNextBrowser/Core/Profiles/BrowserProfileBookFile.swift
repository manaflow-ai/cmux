public import Foundation
import CmuxNextCompat

/// Reads and writes the browser profile book as JSON, off the main thread.
/// A missing or unreadable file loads a fresh book (only the default
/// profile); writes are atomic.
public actor BrowserProfileBookFile {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func load() -> BrowserProfileBook {
        // concurrency-allow: actor-isolated; runs on the actor's executor, never the main thread.
        guard let data = try? Data(contentsOf: url),
              let book = try? JSONCoders.decode(BrowserProfileBook.self, from: data) else { return BrowserProfileBook() }
        return book
    }

    public func save(_ book: BrowserProfileBook) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONCoders.encodePrettySorted(book).write(to: url, options: .atomic)
    }
}
