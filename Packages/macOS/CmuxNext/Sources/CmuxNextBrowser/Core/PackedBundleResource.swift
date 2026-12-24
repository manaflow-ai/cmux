import Foundation

/// Reads a cold bundled text resource that app builds may store raw-deflated as `<name>.<ext>.deflate`
/// (`scripts/cmux-next/pack-webviews-chunks.py`), falling back seamlessly from the raw file (used in
/// `swift test` and unpacked dev trees) to the inflated `.deflate` copy (RFC 1951 via `.zlib`).
nonisolated enum PackedBundleResource {
    static let suffix = "deflate"

    static func url(forResource name: String, withExtension ext: String, in bundle: Bundle = .module) -> URL? {
        bundle.url(forResource: name, withExtension: ext)
            ?? bundle.url(forResource: "\(name).\(ext)", withExtension: suffix)
    }

    static func data(at url: URL) throws -> Data {
        // concurrency-allow: bundled cold resource read once off hot typing paths (or on library-load thread).
        let raw = try Data(contentsOf: url)
        guard url.pathExtension == suffix else { return raw }
        return try (raw as NSData).decompressed(using: .zlib) as Data
    }

    static func data(forResource name: String, withExtension ext: String, in bundle: Bundle = .module) -> Data? {
        guard let url = url(forResource: name, withExtension: ext, in: bundle) else { return nil }
        return try? data(at: url)
    }

    static func string(forResource name: String, withExtension ext: String, in bundle: Bundle = .module) -> String? {
        guard let bytes = data(forResource: name, withExtension: ext, in: bundle) else { return nil }
        return String(data: bytes, encoding: .utf8)
    }
}
