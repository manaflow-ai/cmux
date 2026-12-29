import CmuxNextWebUpdates
public import Foundation

/// Reads the items of a Sparkle appcast (RSS 2.0 with the `sparkle:` namespace) in Rust
/// (`appcast.parse`, cmux-app-ffi src/updater/appcast.rs). Only the fields ``AppcastItem`` needs.
nonisolated public enum AppcastParser {
    public static func parse(_ data: Data) throws -> [AppcastItem] {
        let reply = UpdaterRust.call("appcast.parse", ["xml": String(decoding: data, as: UTF8.self)])
        if let failure = reply as? [String: Any] { throw AppcastParseError(message: failure["error"] as? String ?? "invalid appcast XML") }
        guard let items = reply as? [[String: Any]] else { throw AppcastParseError(message: "invalid appcast XML") }
        return items.map { item in
            func url(_ key: String) -> URL? { (item[key] as? String).flatMap(URL.init(string:)) }
            return AppcastItem(
                version: item["version"] as? String ?? "", displayVersion: item["displayVersion"] as? String,
                title: item["title"] as? String,
                minimumSystemVersion: (item["minimumSystemVersion"] as? String).flatMap(SystemVersion.init),
                maximumSystemVersion: (item["maximumSystemVersion"] as? String).flatMap(SystemVersion.init),
                releaseNotesURL: url("releaseNotesURL"), downloadURL: url("downloadURL"),
                itemDescription: item["description"] as? String,
                date: (item["date"] as? Double).map { Date(timeIntervalSince1970: $0) },
                sparkleChannel: item["channel"] as? String, listsDeltas: item["listsDeltas"] as? Bool ?? false,
                signature: (item["edSignature"] as? String).map { ArchiveSignature(edSignature: $0, length: item["length"] as? Int) })
        }
    }
}
