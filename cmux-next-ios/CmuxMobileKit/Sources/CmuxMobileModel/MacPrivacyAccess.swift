import Foundation

/// What macOS needs from the person at a Mac before cmux there may read a protected place, in the
/// phone's words: which privacy setting (Files & Folders for a named folder, else Full Disk Access),
/// on which Mac, and where it is in System Settings. Nothing on the phone waits on that click: the
/// folder browser shows the place locked and an agent's blocked read stays an ordinary ask.
public enum MacPrivacyAccess: Equatable, Sendable {
    /// Files & Folders: one of the folders macOS asks about by name (`kind`, the protected-folder
    /// list's word: `desktop`, `documents`, ...; nil when the Mac didn't say which).
    case filesAndFolders(kind: String?)
    /// Full Disk Access: the only setting that opens the place.
    case fullDisk

    /// "Allow cmux to access Documents on Studio", or "Give cmux Full Disk Access on Studio".
    public func title(macName: String) -> String {
        switch self {
        case .filesAndFolders(let kind):
            Self.allowTitle(folders: kind.flatMap(Self.folderName(kind:)).map { [$0] } ?? [], macName: macName)
        case .fullDisk:
            String(localized: "mobile.macPrivacy.allowFullDisk", defaultValue: "Give cmux Full Disk Access on \(macName)", bundle: .module)
        }
    }

    /// Where the setting is on the Mac.
    public var settingsPath: String {
        switch self {
        case .filesAndFolders:
            String(localized: "mobile.macPrivacy.where.filesAndFolders",
                   defaultValue: "On the Mac: System Settings > Privacy & Security > Files & Folders", bundle: .module)
        case .fullDisk:
            String(localized: "mobile.macPrivacy.where.fullDisk",
                   defaultValue: "On the Mac: System Settings > Privacy & Security > Full Disk Access", bundle: .module)
        }
    }

    /// "Allow cmux to access Desktop, Documents and Downloads on Studio" (the names in the person's
    /// list style); "this folder" when no name is known.
    public static func allowTitle(folders: [String], macName: String) -> String {
        guard !folders.isEmpty else {
            return String(localized: "mobile.macPrivacy.allowThisFolder", defaultValue: "Allow cmux to access this folder on \(macName)",
                          bundle: .module)
        }
        let names = folders.formatted(.list(type: .and))
        return String(localized: "mobile.macPrivacy.allowFolders", defaultValue: "Allow cmux to access \(names) on \(macName)", bundle: .module)
    }

    /// A locked folder row's short line when its own Files & Folders switch opens it.
    public static var needsFilesAndFolders: String {
        String(localized: "mobile.macPrivacy.needsFilesAndFolders", defaultValue: "Needs Files & Folders Access", bundle: .module)
    }

    /// The person's name of a protected-folder kind (cmux-tui acpmux `data/protected-folders.json`),
    /// nil for a word this build doesn't know.
    public static func folderName(kind: String) -> String? {
        switch kind {
        case "desktop": String(localized: "mobile.macPrivacy.folder.desktop", defaultValue: "Desktop", bundle: .module)
        case "documents": String(localized: "mobile.macPrivacy.folder.documents", defaultValue: "Documents", bundle: .module)
        case "downloads": String(localized: "mobile.macPrivacy.folder.downloads", defaultValue: "Downloads", bundle: .module)
        case "pictures": String(localized: "mobile.macPrivacy.folder.pictures", defaultValue: "Pictures", bundle: .module)
        case "music": String(localized: "mobile.macPrivacy.folder.music", defaultValue: "Music", bundle: .module)
        case "movies": String(localized: "mobile.macPrivacy.folder.movies", defaultValue: "Movies", bundle: .module)
        case "iCloudDrive": String(localized: "mobile.macPrivacy.folder.iCloudDrive", defaultValue: "iCloud Drive", bundle: .module)
        case "cloudStorage": String(localized: "mobile.macPrivacy.folder.cloudStorage", defaultValue: "Cloud Storage", bundle: .module)
        case "volumes": String(localized: "mobile.macPrivacy.folder.volumes", defaultValue: "Removable Volumes", bundle: .module)
        case "network": String(localized: "mobile.macPrivacy.folder.network", defaultValue: "Network Volumes", bundle: .module)
        case "appData": String(localized: "mobile.macPrivacy.folder.appData", defaultValue: "App Data", bundle: .module)
        default: nil
        }
    }

    /// The protected-folder kind of a path on a Mac, as acpmux's `protected_kind_in` finds it
    /// (`data/protected-folders.json`), with the home folder taken from the path itself
    /// (`/Users/<name>/...`): only to name the folder for the person, never to decide anything.
    public static func folderKind(ofPath path: String) -> String? {
        let lower = path.lowercased()
        func under(_ root: String) -> Bool { lower == root || lower.hasPrefix(root + "/") }
        for (root, kind) in [("/volumes", "volumes"), ("/network", "network"), ("/net", "network")] where under(root) {
            return kind
        }
        let parts = lower.split(separator: "/", omittingEmptySubsequences: true)
        let home: String
        if lower == "~" || lower.hasPrefix("~/") {
            home = "~"
        } else {
            guard parts.count >= 3, parts[0] == "users" else { return nil }
            home = "/users/" + parts[1]
        }
        let inHome: [(String, String)] = [
            ("desktop", "desktop"), ("documents", "documents"), ("downloads", "downloads"), ("pictures", "pictures"),
            ("music", "music"), ("movies", "movies"), ("library/mobile documents", "iCloudDrive"),
            ("library/cloudstorage", "cloudStorage"), ("library/containers", "appData"), ("library/group containers", "appData"),
            ("library/mail", "appData"), ("library/messages", "appData"), ("library/safari", "appData"),
            ("library/calendars", "appData"),
        ]
        return inHome.first { under(home + "/" + $0.0) }?.1
    }

    /// The setting that opens a protected-folder kind: its own Files & Folders switch for the
    /// folders macOS asks about by name (hostd `tcc.rs`), else Full Disk Access.
    public static func access(kind: String) -> MacPrivacyAccess {
        switch kind {
        case "desktop", "documents", "downloads", "volumes", "network", "iCloudDrive", "cloudStorage": .filesAndFolders(kind: kind)
        default: .fullDisk
        }
    }

    /// The Mac when the phone doesn't know its name.
    public static var yourMac: String {
        String(localized: "mobile.macPrivacy.yourMac", defaultValue: "your Mac", bundle: .module)
    }

    /// An agent's blocked read (acpmux `externalAccess`): "cmux needs access to <path>".
    public static func externalTitle(target: String) -> String {
        String(localized: "mobile.macPrivacy.external.title", defaultValue: "cmux needs access to \(target)", bundle: .module)
    }

    /// An agent's blocked read: what its Allow once does.
    public static var externalRetry: String {
        String(localized: "mobile.macPrivacy.external.retry",
               defaultValue: "macOS blocked this read. Once it's allowed on the Mac, Allow once tries it again.", bundle: .module)
    }
}
