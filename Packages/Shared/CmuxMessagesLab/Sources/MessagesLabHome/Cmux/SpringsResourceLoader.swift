import Foundation

/// Loads `springs.json` from the first bundle that carries it raw or raw-deflated
/// (`springs.json.deflate`, packed by `scripts/cmux-next/pack-webviews-chunks.py`).
struct SpringsResourceLoader {
    let bundles: [Bundle]

    func loadJSON() -> [String: [String: Any]]? {
        for bundle in bundles {
            guard let data = loadData(from: bundle),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] else {
                continue
            }
            return obj
        }
        return nil
    }

    private func loadData(from bundle: Bundle) -> Data? {
        if let url = bundle.url(forResource: "springs", withExtension: "json"),
           let data = try? Data(contentsOf: url) {
            return data
        }
        guard let url = bundle.url(forResource: "springs.json", withExtension: "deflate"),
              let stored = try? Data(contentsOf: url) else {
            return nil
        }
        return try? (stored as NSData).decompressed(using: .zlib) as Data
    }
}
