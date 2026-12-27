import CmuxNextCompat
public import Foundation

/// The browser profiles classic cmux saved in this app's own defaults (`browserProfiles.v1`: a JSON
/// array of `{id, displayName, createdAt, isBuiltInDefault}` written by classic's
/// `BrowserProfileRepository`). Read only: cmux never changes the key, so classic still finds it.
public nonisolated struct ClassicBrowserProfileList: Hashable, Sendable {
    public static let defaultsKey = "browserProfiles.v1"
    /// Classic's built-in default profile. It is this app's `default` profile, never a second one.
    static let builtInDefaultID = "52b43c05-4a1d-45d3-8fd5-9ef94952e445"

    /// The custom profiles in classic's order. The id is classic's UUID, which also names the
    /// profile's `WKWebsiteDataStore`, so its old data stays reachable.
    public private(set) var profiles: [BrowserProfileRecord] = []
    /// Entries that could not be read; an unreadable list counts as one.
    public private(set) var unreadable = 0

    /// `data` is the stored value, nil when classic never ran here.
    public init(data: Data?) {
        guard let data else { return }
        guard let entries = try? JSONCoders.decode([Entry].self, from: data) else {
            unreadable = 1
            return
        }
        var seen: Set<String> = [Self.builtInDefaultID]
        for entry in entries {
            guard let id = entry.id, let name = entry.name else {
                unreadable += 1
                continue
            }
            guard seen.insert(id).inserted else { continue }
            profiles.append(BrowserProfileRecord(id: id, name: name))
        }
    }

    /// One entry, decoded on its own so a damaged one never hides the others.
    private struct Entry: Decodable {
        var id: String?
        var name: String?

        enum CodingKeys: String, CodingKey {
            case id, displayName
        }

        init(from decoder: any Decoder) throws {
            guard let c = try? decoder.container(keyedBy: CodingKeys.self) else { return }
            id = (try? c.decode(UUID.self, forKey: .id))?.uuidString.lowercased()
            name = (try? c.decode(String.self, forKey: .displayName)).map(Self.storableName)
        }

        /// Classic took any name that was not blank. This app and its daemon refuse control
        /// characters and long names, and one refused name would stop the copy of every profile.
        private static func storableName(_ name: String) -> String {
            let printable = name.unicodeScalars.map { $0.properties.generalCategory == .control ? " " : String($0) }.joined()
            var bounded = printable.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64)
            // The daemon's limit counts scalars (256), and one emoji can be many.
            while bounded.unicodeScalars.count > 256 { bounded.removeLast() }
            return bounded.isEmpty ? "?" : String(bounded)
        }
    }
}
