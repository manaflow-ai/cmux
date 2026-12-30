public import Foundation
import CmuxNextCompat

/// The signed flags document the nightly publishes beside its notes (`notes/flags.json`, from the
/// reviewed `release-notes/next/flags.json`), read for its per-PR kill switches:
///
///     {"version": 1, "default": {"DisabledFeatures": ["pr-23456"]},
///      "cohorts": {"dev": {"DisabledFeatures": []}}}
///
/// A cohort's keys replace the default's, as cmux-tui's reader does (`feature_flags.rs`); the app's
/// cohort is its release ring (`updates.channel`). Only `pr-<N>` entries are kill switches; the
/// other names are cmux-tui's invite-wave features.
nonisolated public struct KillSwitchDocument: Equatable, Sendable {
    public let seq: Int?
    private let defaultKeys: [String]?
    private let cohortKeys: [String: [String]]

    /// Nil unless `data` is an unexpired version 1 document.
    public init?(data: Data, now: Date = Date()) {
        // JSONSerialization reads `true` as an NSNumber that `as? Int` takes for 1; a Decodable Int
        // takes only an integer.
        guard let meta = try? JSONCoders.decode(KillSwitchDocumentMeta.self, from: data),
              meta.version == 1,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let seq = meta.seq, seq < 0 { return nil }
        if let issuedAt = meta.issuedAt, issuedAt < 0 { return nil }
        if let expiresAt = meta.expiresAt {
            if expiresAt <= 0 { return nil }
            if let issuedAt = meta.issuedAt, expiresAt < issuedAt { return nil }
            let nowSeconds = Int(now.timeIntervalSince1970)
            if nowSeconds > 0 && nowSeconds >= expiresAt { return nil }
        }
        seq = meta.seq
        func disabled(_ object: Any?) -> [String]? {
            ((object as? [String: Any])?["DisabledFeatures"] as? [Any])?.compactMap { $0 as? String }
        }
        defaultKeys = disabled(root["default"])
        var cohorts: [String: [String]] = [:]
        for (name, object) in root["cohorts"] as? [String: Any] ?? [:] {
            if let keys = disabled(object) { cohorts[name] = keys }
        }
        cohortKeys = cohorts
    }

    /// The `pr-<N>` switches this document turns off for `cohort`.
    public func off(cohort: String) -> Set<String> {
        Set((cohortKeys[cohort] ?? defaultKeys ?? []).filter { key in
            guard key.hasPrefix("pr-") else { return false }
            let number = key.dropFirst(3)
            return !number.isEmpty && number.first != "0" && number.allSatisfy(\.isASCII) && number.allSatisfy(\.isNumber)
        })
    }
}

/// The document's metadata decoded strictly: `true`, strings, and floats are not valid integers.
nonisolated private struct KillSwitchDocumentMeta: Decodable {
    let version: Int
    let seq: Int?
    let issuedAt: Int?
    let expiresAt: Int?

    nonisolated enum CodingKeys: String, CodingKey {
        case version, seq
        case issuedAt = "issued_at"
        case expiresAt = "expires_at"
    }
}
