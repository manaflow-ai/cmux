public import Foundation
import CmuxNextCompat

/// Finds installed browsers and their profiles, and what each profile can
/// import. Reads only folder listings, `Local State` and `profiles.ini`; no
/// browsing data. Runs off the main thread (it touches the file system).
public struct BrowserSourceDetector: Sendable {
    public var environment: ImportEnvironment

    public init(environment: ImportEnvironment) {
        self.environment = environment
    }

    /// Every browser detection probes: the registry's offered ones (not the automation Chrome,
    /// ``ImportBrowser/isOffered``), then the ones ``BrowserSourceDiscovery`` finds from their
    /// folders. Discovery knows every registry row, so a skipped row's folder is not found again.
    public func candidates() -> [ImportBrowser] {
        let registry = ImportBrowser.allCases
        return ImportBrowser.offered + BrowserSourceDiscovery(environment: environment).browsers(known: registry)
    }

    /// Each found browser once; a profile folder that two rows share
    /// (ungoogled-chromium and Chromium, Zen and Zen Twilight) is listed
    /// only under the first row.
    ///
    /// - Parameter browsers: the browsers to probe; nil probes ``candidates()``.
    public func detect(_ browsers: [ImportBrowser]? = nil) -> [BrowserSource] {
        var seen = Set<String>()
        let keychain = KeychainNames(environment.safeStorageNames)
        return (browsers ?? candidates()).compactMap { browser in
            // A cancelled scan (the import window closed) stops probing at the next browser.
            guard !Task.isCancelled, var source = detect(browser, keychain: keychain) else { return nil }
            source.profiles = source.profiles.filter { seen.insert($0.path.standardizedFileURL.path).inserted }
            // A folder found by discovery that holds nothing cmux imports is not offered.
            if source.browser.isFoundOnDisk, !source.profiles.contains(where: { !$0.importableKinds.isEmpty }) { return nil }
            return source.profiles.isEmpty ? nil : source
        }
    }

    public func detect(_ browser: ImportBrowser) -> BrowserSource? {
        detect(browser, keychain: KeychainNames(environment.safeStorageNames))
    }

    private func detect(_ browser: ImportBrowser, keychain: KeychainNames) -> BrowserSource? {
        guard var source = detectFiles(keychain.completing(browser, home: environment.homeDirectory)) else { return nil }
        // Kinds the registry marks unreadable for this browser.
        let unsupported = Set((browser.row?.unsupportedKinds ?? []).compactMap(ImportDataKind.init(rawValue:)))
        guard !unsupported.isEmpty else { return source }
        for index in source.profiles.indices {
            for kind in unsupported where source.profiles[index].availability[kind] != nil && source.profiles[index].availability[kind] != .absent {
                source.profiles[index].availability[kind] = .unsupported(.exportFromSource)
            }
        }
        return source
    }

    private func detectFiles(_ browser: ImportBrowser) -> BrowserSource? {
        guard browser.row != nil else { return nil }
        let directory = environment.dataDirectory(browser)
        let appURL = browser.bundleIDs.lazy.compactMap(environment.locateApp).first
            ?? browser.appNames.lazy.compactMap(environment.locateAppNamed).first
        let webKitCookies = browser.family.isPrivateStore ? webKitCookieFile(browser) : nil
        // A folder in another app's container is never looked at by a build that may not (a try copy).
        let mayLook = environment.mayLook(at: directory)
        guard (mayLook && FileManager.default.fileExists(atPath: directory.path)) || webKitCookies != nil else { return nil }
        switch browser.family {
        case .chromium:
            guard mayLook else { return nil }
            let entries = browser.profileIsDataDirectory ? Self.rootProfileEntries(directory, browser: browser) : ChromiumProfileList().entries(in: directory)
            let profiles = entries.map { entry in
                let path = entry.directoryName.isEmpty ? directory : directory.appending(path: entry.directoryName, directoryHint: .isDirectory)
                let avatar = entry.avatarFileName.map { path.appending(path: $0) }.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
                var availability = Self.chromiumAvailability(path, browser: browser)
                if browser.bookmarksFormat == .noStore || browser.bookmarksFormat == .htmlExport {
                    availability[.bookmarks] = .absent
                }
                if browser.safeStorageService == nil {
                    // No known Keychain item: the encrypted kinds cannot be read.
                    for kind in [ImportDataKind.passwords, .cookies] where availability[kind] == .available {
                        availability[kind] = .unsupported(.sourceEncrypted)
                    }
                }
                var bookmarksFile: URL?
                if browser.bookmarksFormat == .arcSidebar, let sidebar = browser.row?.sidebarFile.map(environment.file),
                   FileManager.default.fileExists(atPath: sidebar.path) {
                    availability[.bookmarks] = .available
                    bookmarksFile = sidebar
                }
                return BrowserSourceProfile(browser: browser, directoryName: entry.directoryName, displayName: entry.displayName,
                                            path: path, availability: availability, avatar: avatar, color: entry.color,
                                            bookmarksFile: bookmarksFile)
            }
            return profiles.isEmpty ? nil : BrowserSource(browser: browser, appURL: appURL, profiles: profiles)
        case .firefox:
            guard mayLook else { return nil }
            let profiles = FirefoxProfileList().entries(in: directory).map { entry in
                BrowserSourceProfile(browser: browser, directoryName: entry.directoryName, displayName: entry.displayName,
                                     path: entry.path, availability: Self.firefoxAvailability(entry.path, browser: browser))
            }
            return profiles.isEmpty ? nil : BrowserSource(browser: browser, appURL: appURL, profiles: profiles)
        case .safari:
            guard mayLook else { return nil }
            let cookies = browser.safariCookieFile.map { environment.homeDirectory.appending(path: $0) }.flatMap { environment.mayLook(at: $0) ? $0 : nil }
            let availability = Self.safariAvailability(directory, cookies: cookies, access: environment.access)
            let blocked = availability.values.contains(.needsFullDiskAccess)
            let profile = BrowserSourceProfile(browser: browser, directoryName: "Safari", displayName: browser.displayName,
                                               path: directory, availability: availability)
            guard blocked || !profile.importableKinds.isEmpty else { return nil }
            return BrowserSource(browser: browser, appURL: appURL, profiles: [profile], needsFullDiskAccess: blocked)
        case .webkit, .other:
            // Listed so the user sees why nothing moves; their own HTML export is the path.
            // Cookies are WebKit's own store for the app (Orion, ChatGPT Classic), when it has one.
            let reason: UnsupportedReason = browser.bookmarksFormat == .htmlExport ? .exportFromSource : .unknownFormat
            let bookmarks: DataAvailability = browser.bookmarksFormat == .noStore ? .absent : .unsupported(reason)
            let cookies: DataAvailability = webKitCookies.map { file in
                switch FileAccess.probe(file) {
                case .readable: browser.refusesSessionData ? .unsupported(.refusedForPrivacy) : .available
                case .denied: .needsFullDiskAccess
                case .missing: .absent
                }
            } ?? .unsupported(.unknownFormat)
            let profile = BrowserSourceProfile(browser: browser, directoryName: "Default", displayName: browser.displayName, path: directory,
                                               availability: [.bookmarks: bookmarks, .history: .unsupported(.unknownFormat),
                                                              .cookies: cookies, .passwords: .unsupported(.exportFromSource)],
                                               cookiesFile: cookies == .available ? webKitCookies : nil)
            return BrowserSource(browser: browser, appURL: appURL, profiles: [profile])
        }
    }

    /// A WebKit app's cookie store: the registry's file, else the one
    /// URLSession and WKWebView keep for its bundle id in `Library/HTTPStorages`.
    func webKitCookieFile(_ browser: ImportBrowser) -> URL? {
        #if CMUX_NO_BROWSER_DATA_IMPORT || CMUX_NO_COOKIE_IMPORT
        return nil
        #else
        let files = (browser.safariCookieFile.map { [$0] } ?? [])
            + browser.bundleIDs.map { "Library/HTTPStorages/\($0).binarycookies" }
        return files.map(environment.file).first { environment.mayLook(at: $0) && FileManager.checked.fileExists(atPath: $0.path) }
        #endif
    }

    /// Opera's layout: the data folder itself is the profile; newer builds
    /// may also list `Default` / `Profile N` in `Local State`, so both count.
    static func rootProfileEntries(_ directory: URL, browser: ImportBrowser) -> [ChromiumProfileList.Entry] {
        let root = ChromiumProfileList.Entry(directoryName: "", displayName: browser.displayName)
        let listed = ChromiumProfileList().entries(in: directory).filter { !$0.directoryName.isEmpty }
        let rootHasData = ["Bookmarks", "Preferences", "History"].contains {
            FileManager.default.fileExists(atPath: directory.appending(path: $0).path)
        }
        return rootHasData || listed.isEmpty ? [root] + listed : listed
    }

    /// The cookie database of a Chromium profile (`Network/Cookies` since
    /// Chromium 96, `Cookies` before).
    public static func chromiumCookieFile(_ profile: URL) -> URL? {
        #if CMUX_NO_BROWSER_DATA_IMPORT || CMUX_NO_COOKIE_IMPORT
        return nil
        #else
        for name in ["Network/Cookies", "Cookies"] {
            let url = profile.appending(path: name)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
        #endif
    }

    static func chromiumAvailability(_ profile: URL, browser: ImportBrowser) -> [ImportDataKind: DataAvailability] {
        #if CMUX_NO_BROWSER_DATA_IMPORT
        return [:]
        #else
        let files = browser.source?.files
        func present(_ name: String?) -> Bool { name.map { FileManager.default.fileExists(atPath: profile.appending(path: $0).path) } ?? false }
        let sessions = profile.appending(path: "Sessions")
        let sessionLogs = (try? FileManager.checked.contentsOfDirectory(atPath: sessions.path)) ?? []
        let hasSession = sessionLogs.contains { $0.hasPrefix("Session_") } || present("Current Session")
        return [
            .bookmarks: present(files?.bookmarks ?? "Bookmarks") ? .available : .absent,
            .history: present(files?.history ?? "History") ? .available : .absent,
            .openTabs: hasSession ? .available : .absent,
            .extensions: present("Extensions") ? .available : .absent,
            .searchEngines: present("Preferences") ? .available : .absent,
            // Read only after the consent step (PasswordImporter).
            .passwords: !present(files?.passwords ?? "Login Data") ? .absent : browser.readsSavedPasswords ? .available : .unsupported(.exportFromSource),
            .cookies: chromiumCookieFile(profile) != nil ? .available : .absent,
        ]
        #endif
    }

    /// A Firefox profile's session stores, newest first.
    static let firefoxSessionFiles = ["sessionstore-backups/recovery.jsonlz4", "sessionstore.jsonlz4", "sessionstore-backups/previous.jsonlz4"]

    static func firefoxAvailability(_ profile: URL, browser: ImportBrowser) -> [ImportDataKind: DataAvailability] {
        #if CMUX_NO_BROWSER_DATA_IMPORT
        return [:]
        #else
        func present(_ name: String) -> Bool { FileManager.default.fileExists(atPath: profile.appending(path: name).path) }
        let places: DataAvailability = present("places.sqlite") ? .available : .absent
        let refuse = browser.refusesSessionData
        func session(_ value: DataAvailability) -> DataAvailability {
            refuse && value != .absent ? .unsupported(.refusedForPrivacy) : value
        }
        return [
            .bookmarks: places,
            .history: session(places),
            .openTabs: session(Self.firefoxSessionFiles.contains(where: present) ? .available : .absent),
            .extensions: present("extensions.json") ? .unsupported(.notChromeExtensions) : .absent,
            .searchEngines: present("search.json.mozlz4") ? .available : .absent,
            // Firefox keeps passwords in logins.json, sealed with the NSS key store key4.db.
            .passwords: session(firefoxPasswords(profile, present: present("logins.json"))),
            .cookies: session(present("cookies.sqlite") ? .available : .absent),
        ]
        #endif
    }

    static func firefoxPasswords(_ profile: URL, present: Bool) -> DataAvailability {
        #if CMUX_NO_PASSWORD_IMPORT
        // The cx-f58x notary test build has no Firefox password reader.
        return present ? .unsupported(.exportFromSource) : .absent
        #else
        return FirefoxLoginReader.hasLogins(profile) ? .available : present ? .unsupported(.exportFromSource) : .absent
        #endif
    }

    static func safariAvailability(_ directory: URL, cookies: URL?,
                                   access: (URL) -> FileAccess = FileAccess.probe) -> [ImportDataKind: DataAvailability] {
        #if CMUX_NO_BROWSER_DATA_IMPORT
        return [:]
        #else
        func state(_ url: URL) -> DataAvailability {
            switch access(url) {
            case .readable: .available
            case .denied: .needsFullDiskAccess
            case .missing: .absent
            }
        }
        return [
            .bookmarks: state(directory.appending(path: "Bookmarks.plist")),
            .history: state(directory.appending(path: "History.db")),
            .cookies: cookies.map(state) ?? .absent,
            .passwords: .unsupported(.exportFromSource),
            // A Mac setting (NSPreferredWebServices), not a file in Safari's folder: a provider is set.
            .searchEngines: BrowserDataReader.safariServices() != nil ? .available : .absent,
        ]
        #endif
    }
}
