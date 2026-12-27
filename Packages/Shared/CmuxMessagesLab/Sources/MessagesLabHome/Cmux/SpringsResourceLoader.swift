import Foundation

/// Loads `springs.json` from the first bundle that carries it raw or raw-deflated
/// (`springs.json.deflate`, packed by `scripts/cmux-next/pack-webviews-chunks.py`).
func loadSpringsJSON(from bundles: [Bundle]) -> [String: [String: Any]]? {
    for bundle in bundles {
        guard let data = loadSpringsData(from: bundle),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] else {
            continue
        }
        return obj
    }
    return nil
}

private func loadSpringsData(from bundle: Bundle) -> Data? {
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
