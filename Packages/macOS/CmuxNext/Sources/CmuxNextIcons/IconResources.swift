import CmuxNextCompat
import Foundation
import os

/// Finds this target's resource bundle without `Bundle.module`, which traps
/// when the bundle is missing (the app's folder deleted while it runs). The
/// search matches CmuxNextDesign's `ModuleResourceBundle`; this leaf target
/// cannot import it.
nonisolated enum IconResources {
    static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "icons")

    private nonisolated final class Anchor {}

    /// The contents of `<name>.json` in the bundle (or `<name>.json.deflate` raw-deflated by
    /// `pack-webviews-chunks.py` in app builds), or nil when missing or unreadable.
    static func json(named name: String) -> Data? {
        let code = Bundle(for: Anchor.self)
        let directories = [
            Bundle.main.resourceURL,
            code.resourceURL,
            Bundle.main.bundleURL,
            // `swift test` puts module bundles beside the .xctest bundle.
            code.bundleURL.deletingLastPathComponent(),
        ].compactMap { $0 }
        guard let bundle = directories.lazy
            .compactMap({ Bundle(url: $0.appending(path: "CmuxNext_CmuxNextIcons.bundle", directoryHint: .isDirectory)) })
            .first else {
            logger.error("icon resource \(name, privacy: .public).json not found")
            return nil
        }
        return json(named: name, in: bundle)
    }

    static func json(named name: String, in bundle: Bundle) -> Data? {
        if let url = bundle.url(forResource: name, withExtension: "json") {
            do {
                return try Data(contentsOf: url)
            } catch {
                logger.error("icon resource \(name, privacy: .public).json unreadable: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }
        if let packed = bundle.url(forResource: "\(name).json", withExtension: "deflate") {
            do {
                let stored = try Data(blockingContentsOf: packed)
                return try (stored as NSData).decompressed(using: .zlib) as Data
            } catch {
                logger.error("icon resource \(name, privacy: .public).json.deflate unreadable: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }
        logger.error("icon resource \(name, privacy: .public).json not found")
        return nil
    }
}
