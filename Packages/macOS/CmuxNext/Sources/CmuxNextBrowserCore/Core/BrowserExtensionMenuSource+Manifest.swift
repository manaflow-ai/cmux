import CmuxNextCompat
public import Foundation

extension BrowserExtensionMenuSource {
    private nonisolated struct LossyString: Decodable {
        let value: String?
        init(from decoder: any Decoder) throws {
            value = try? decoder.singleValueContainer().decode(String.self)
        }
    }

    private nonisolated struct WireManifest: Decodable {
        let icons: [String: LossyString]?
        let permissions: [LossyString]?
        let shortName: String?
        let defaultLocale: String?
        enum CodingKeys: String, CodingKey {
            case icons, permissions
            case shortName = "short_name"
            case defaultLocale = "default_locale"
        }
        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            icons = try? c.decodeIfPresent([String: LossyString].self, forKey: .icons)
            permissions = try? c.decodeIfPresent([LossyString].self, forKey: .permissions)
            shortName = try? c.decodeIfPresent(String.self, forKey: .shortName)
            defaultLocale = try? c.decodeIfPresent(String.self, forKey: .defaultLocale)
        }
    }

    /// The source for an installed extension `id` named `name` whose files are
    /// in `folder`, from its `manifest.json`. An unreadable manifest gives a
    /// source with no icon that may add rows.
    ///
    /// Chrome picks the menu icon the same way (`ExtensionIconManager`): the
    /// manifest `icons` entry of the smallest size at least 16 px for 1x and
    /// 32 px for 2x, else the largest one.
    public init(id: String, name: String, folder: URL, fileManager: FileManager = .default) {
        let manifestURL = folder.appendingPathComponent("manifest.json")
        guard let data = fileManager.contents(atPath: manifestURL.path),
              let manifest = try? JSONCoders.decode(WireManifest.self, from: data) else {
            self.init(id: id, name: name)
            return
        }
        let iconEntries: [(String, String)] = (manifest.icons ?? [:]).compactMap { key, entry in
            entry.value.map { (key, $0) }
        }
        self.init(id: id, name: name, iconEntries: iconEntries, permissions: (manifest.permissions ?? []).compactMap(\.value),
                  rawShortName: manifest.shortName, defaultLocale: manifest.defaultLocale, folder: folder, fileManager: fileManager)
    }

    /// Pure apart from reading `_locales` for a `__MSG_…__` short name.
    package init(id: String, name: String, manifest: [String: Any], folder: URL, fileManager: FileManager) {
        let iconEntries: [(String, String)] = (manifest["icons"] as? [String: Any] ?? [:]).compactMap { key, value in
            (value as? String).map { (key, $0) }
        }
        let permissions = (manifest["permissions"] as? [Any] ?? []).compactMap { $0 as? String }
        self.init(id: id, name: name, iconEntries: iconEntries, permissions: permissions,
                  rawShortName: manifest["short_name"] as? String, defaultLocale: manifest["default_locale"] as? String,
                  folder: folder, fileManager: fileManager)
    }

    private init(id: String, name: String, iconEntries: [(String, String)], permissions: [String],
                 rawShortName: String?, defaultLocale: String?, folder: URL, fileManager: FileManager) {
        var sizes: [(Int, String)] = []
        for (key, file) in iconEntries {
            guard let size = Int(key), !file.isEmpty else { continue }
            sizes.append((size, folder.appendingPathComponent(file.hasPrefix("/") ? String(file.dropFirst()) : file).path))
        }
        sizes.sort { $0.0 < $1.0 }
        func pick(_ minimum: Int) -> String? { (sizes.first { $0.0 >= minimum } ?? sizes.last)?.1 }
        let shortName = rawShortName.flatMap {
            Self.localizedManifestString($0, defaultLocale: defaultLocale, folder: folder, fileManager: fileManager)
        }
        self.init(id: id, name: name, shortName: shortName, icon1x: pick(16), icon2x: pick(32),
                  mayAddMenuItems: permissions.contains("contextMenus") || permissions.contains("menus"))
    }

    /// `value`, or its message from the default locale when it is `__MSG_name__`.
    private static func localizedManifestString(_ value: String, defaultLocale: String?, folder: URL,
                                                fileManager: FileManager) -> String? {
        guard value.hasPrefix("__MSG_"), value.hasSuffix("__"), value.count > 8 else { return value.isEmpty ? nil : value }
        let key = String(value.dropFirst(6).dropLast(2)).lowercased()
        guard let locale = defaultLocale,
              let data = fileManager.contents(atPath: folder.appendingPathComponent("_locales/\(locale)/messages.json").path),
              let messages = try? JSONCoders.decode([String: LocalizedMessageEntry].self, from: data) else { return nil }
        return (messages.first { $0.key.lowercased() == key }?.value.message).flatMap { $0.isEmpty ? nil : $0 }
    }
}

private nonisolated struct LocalizedMessageEntry: Decodable {
    let message: String?
    enum CodingKeys: String, CodingKey { case message }
    init(from decoder: any Decoder) throws {
        let c = try? decoder.container(keyedBy: CodingKeys.self)
        message = try? c?.decodeIfPresent(String.self, forKey: .message)
    }
}
