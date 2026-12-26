public import Foundation

/// A browser found on this Mac, with its profiles.
public struct BrowserSource: Sendable, Identifiable, Equatable {
    public var browser: ImportBrowser
    /// The installed app, when one was found (icon, "installed" label).
    public var appURL: URL?
    public var profiles: [BrowserSourceProfile]
    /// Set when the data directory exists but macOS blocks reading it.
    public var needsFullDiskAccess: Bool

    public var id: String { browser.rawValue }

    public init(browser: ImportBrowser, appURL: URL?, profiles: [BrowserSourceProfile], needsFullDiskAccess: Bool = false) {
        self.browser = browser
        self.appURL = appURL
        self.profiles = profiles
        self.needsFullDiskAccess = needsFullDiskAccess
    }

    /// Reflect only the stores the helper can actually import. Keep any availability
    /// already verified in the app and leave blocked sign-ins out of the plan.
    package mutating func applySafariAccess(bookmarks: Bool, history: Bool) {
        guard browser == .safari, bookmarks || history else { return }
        for index in profiles.indices {
            var availability = profiles[index].availability
            for (kind, state) in availability where state == .needsFullDiskAccess {
                availability[kind] = .absent
            }
            if bookmarks { availability[.bookmarks] = .available }
            if history { availability[.history] = .available }
            profiles[index].availability = availability
        }
        needsFullDiskAccess = false
    }
}

/// One profile of a source browser ("Default", "Profile 1", a Firefox
/// profile folder, or Safari's single store).
public struct BrowserSourceProfile: Sendable, Identifiable, Hashable, Codable {
    public var browser: ImportBrowser
    /// The folder name inside the data directory ("Default", "Profile 2",
    /// "Profiles/abcd.default-release"); stable across launches.
    public var directoryName: String
    /// The name the source shows ("Work", "Personal").
    public var displayName: String
    /// Absolute path of the profile folder.
    public var path: URL
    public var availability: [ImportDataKind: DataAvailability]
    /// The profile's account picture, when the source saved one (Chromium).
    public var avatar: URL?
    /// The profile's color in the source as 0xRRGGBB (Chromium), when it has one.
    public var color: UInt32?
    /// The file the bookmarks reader opens, when it is not the format's
    /// file inside `path` (Arc: the shared `StorableSidebar.json`).
    public var bookmarksFile: URL?
    /// The cookie store of a WebKit app (`Library/HTTPStorages/<bundle id>.binarycookies`);
    /// nil for the browsers whose cookie file sits in `path` or a registry path.
    public var cookiesFile: URL?

    /// `<browser>/<directory>`: stable key for mappings and stored data.
    public var id: String { "\(browser.rawValue)/\(directoryName)" }

    public init(browser: ImportBrowser, directoryName: String, displayName: String, path: URL,
                availability: [ImportDataKind: DataAvailability], avatar: URL? = nil, color: UInt32? = nil, bookmarksFile: URL? = nil,
                cookiesFile: URL? = nil) {
        self.browser = browser
        self.directoryName = directoryName
        self.displayName = displayName
        self.path = path
        self.availability = availability
        self.avatar = avatar
        self.color = color
        self.bookmarksFile = bookmarksFile
        self.cookiesFile = cookiesFile
    }

    public func availability(of kind: ImportDataKind) -> DataAvailability {
        availability[kind] ?? .absent
    }

    /// Whether macOS is blocking this profile until cmux has Full Disk
    /// Access. The onboarding row uses this to keep Safari in the list while
    /// it explains why the data cannot be imported yet.
    public var needsFullDiskAccess: Bool {
        availability.values.contains(.needsFullDiskAccess)
    }

    /// The database the history reader opens; nil for browsers cmux reads no history from.
    public var historyFile: URL? {
        switch browser.family {
        case .chromium: path.appending(path: "History")
        case .firefox: path.appending(path: "places.sqlite")
        case .safari: path.appending(path: "History.db")
        case .webkit, .other: nil
        }
    }

    /// Kinds this profile can import now.
    public var importableKinds: [ImportDataKind] {
        ImportDataKind.allCases.filter { availability(of: $0).isImportable }
    }
}
