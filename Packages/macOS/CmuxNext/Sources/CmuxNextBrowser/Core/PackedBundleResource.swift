import CmuxNextCompat
import Foundation

/// Reads cold bundled text resources from ``bundle`` that app builds may store raw-deflated as
/// `<name>.<ext>.deflate` (`scripts/cmux-next/pack-webviews-chunks.py`), falling back seamlessly
/// from the raw file (used in `swift test` and unpacked dev trees) to the inflated `.deflate` copy
/// (RFC 1951 via `.zlib`).
nonisolated struct PackedBundleResource: Sendable {
    static let suffix = "deflate"

    let bundle: Bundle

    init(bundle: Bundle = .module) {
        self.bundle = bundle
    }

    func url(forResource name: String, withExtension ext: String) -> URL? {
        bundle.url(forResource: name, withExtension: ext)
            ?? bundle.url(forResource: "\(name).\(ext)", withExtension: Self.suffix)
    }

    func data(at url: URL) throws -> Data {
        let raw = try Data(blockingContentsOf: url)
        guard url.pathExtension == Self.suffix else { return raw }
        return try (raw as NSData).decompressed(using: .zlib) as Data
    }

    func data(forResource name: String, withExtension ext: String) -> Data? {
        guard let url = url(forResource: name, withExtension: ext) else { return nil }
        return try? data(at: url)
    }

    func string(forResource name: String, withExtension ext: String) -> String? {
        guard let bytes = data(forResource: name, withExtension: ext) else { return nil }
        return String(data: bytes, encoding: .utf8)
    }
}
