import CmuxNextPages
import CmuxNextSettings
import Foundation

/// The keys a file page may write through `cmux.<page>.setPreference` (PAGE-PREFS).
extension FilePageProvider {
    /// Keys only the host (or the user in Settings) writes, never a page.
    nonisolated static let hostOnlyKeys: Set<String> = ["markdown.remoteImages", "files.roots"]

    nonisolated static func isPreferenceKey(_ key: String, section: String) -> Bool {
        guard !hostOnlyKeys.contains(key), !hostOnlyKeys.contains(where: { key.hasPrefix($0 + ".") }) else { return false }
        let parts = key.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2, parts.count <= 6, parts[0] == section, key.count <= 96 else { return false }
        return parts.dropFirst().allSatisfy { part in
            guard let first = part.first, first.isLetter, first.isASCII else { return false }
            return part.allSatisfy { ($0.isLetter || $0.isNumber) && $0.isASCII }
        }
    }

    /// `cmux.<page>.setPreference {key, value}`: one `<section>.<dotted key>` (PAGE-PREFS).
    func setPreference(_ params: JSONValue, host: any FilePageHosting, userGesture: Bool) async throws {
        guard let key = params["key"]?.stringValue, Self.isPreferenceKey(key, section: kind.section) else {
            throw PageError.invalidParams("key must be a \(kind.section).* setting")
        }
        let value = params["value"] ?? .null
        guard value.compactText.utf8.count <= Self.preferenceValueLimit else { throw PageError.invalidParams("value is too large") }
        // The user's own write only for a call backed by a real gesture; else the page's.
        try await host.setPreference(key: key, value: value, by: userGesture ? .user : .caller("page"))
    }
}
