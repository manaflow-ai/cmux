import Foundation
import os

/// A small app-local JSON object of strings (`WorkspaceBackgroundStore`'s files), read once at launch.
enum StringMapFile {
    /// The string entries of the file at `url`. `complete` is false when
    /// the file is a JSON object some of whose entries are not themes (a
    /// newer format), or could not be read: it is kept. A file that is not
    /// a JSON object at all (a damaged write) is moved aside to
    /// `<name>.corrupt` (`<name>.corrupt-<uuid>` when that exists, never over it) and
    /// reads as empty.
    nonisolated static func read(_ url: URL, logger: Logger) -> (themes: [String: String], complete: Bool) {
        let manager = FileManager.default
        guard manager.fileExists(atPath: url.path) else { return ([:], true) }
        // concurrency-allow: called from a detached task in load(), off the main actor
        guard let data = try? Data(contentsOf: url) else { return ([:], false) }
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            let first = url.appendingPathExtension("corrupt")
            let aside = manager.fileExists(atPath: first.path) ? url.appendingPathExtension("corrupt-\(UUID().uuidString)") : first
            do {
                try manager.moveItem(at: url, to: aside)
                logger.error("\(url.lastPathComponent, privacy: .public) is not JSON; moved it to \(aside.lastPathComponent, privacy: .public)")
                return ([:], true)
            } catch {
                logger.error("\(url.lastPathComponent, privacy: .public) is not JSON and could not be moved aside: \(String(describing: error), privacy: .public)")
                return ([:], false)
            }
        }
        let themes = object.compactMapValues { $0 as? String }
        return (themes, themes.count == object.count)
    }
}
