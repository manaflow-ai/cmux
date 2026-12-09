#if DEBUG
import Foundation

/// Mock mode's Macs' folders: one small home folder per Mac, with the lock a real Mac reports
/// (Documents protected without Full Disk Access; `~/.ssh` and Library open, T45), and this iPhone's grant on
/// each Mac as hostd records it. Launch arguments pick the Mac's side: `-cmux-mobile-folders-off`
/// (Let iPhones Browse Folders is off), `-cmux-mobile-folders-older` (a Mac from before folder
/// browsing), `-cmux-mobile-folders-full-disk` (cmux has Full Disk Access), `-cmux-mobile-folders-slow`
/// (each answer takes 5 s, so the browser's loading state can be seen). Its refusals carry only
/// the Mac's close code; ``MacFolderBrowsing`` words them with the Mac's name.
public final class MockMacFolderHost {
    public static let home = "/Users/aziz"
    /// Macs that hold this iPhone's grant.
    public private(set) var granted: Set<String> = []
    /// The grants sent, in order (`macID`, trigger), for tests.
    public private(set) var grants: [(macID: String, trigger: MacFolderGrantTrigger)] = []
    /// The revokes sent, for tests.
    public private(set) var revokes: [String] = []
    public var support: MacFolderSupport
    public var fullDisk: Bool
    /// How long the Mac takes to answer each request: a moment, or long enough to see the loading
    /// state (`-cmux-mobile-folders-slow`).
    public var latency: Duration

    public init(arguments: [String] = ProcessInfo.processInfo.arguments) {
        if arguments.contains("-cmux-mobile-folders-off") {
            support = .switchedOff
        } else if arguments.contains("-cmux-mobile-folders-older") {
            support = .older
        } else {
            support = .serves
        }
        fullDisk = arguments.contains("-cmux-mobile-folders-full-disk")
        latency = arguments.contains("-cmux-mobile-folders-slow") ? .seconds(5) : .milliseconds(150)
    }

    /// The Mac forgot every grant (its switch turned off and on).
    public func forgetGrants() { granted = [] }

    func status(on macID: String) throws -> MacFolderStatus {
        try refuseIfOff()
        return MacFolderStatus(granted: granted.contains(macID), home: Self.home, fullDisk: fullDisk)
    }

    func grant(on macID: String, trigger: MacFolderGrantTrigger) throws -> MacFolderStatus {
        try refuseIfOff()
        granted.insert(macID)
        grants.append((macID, trigger))
        return MacFolderStatus(granted: true, home: Self.home, fullDisk: fullDisk)
    }

    func revoke(on macID: String) throws {
        try refuseIfOff()
        granted.remove(macID)
        revokes.append(macID)
    }

    func list(_ requested: String, hidden: Bool, on macID: String) throws -> MacFolderListing {
        try refuseIfOff()
        guard granted.contains(macID) else { throw MacFolderError(code: "not_granted", message: "") }
        let path = requested == "~" ? Self.home : requested.hasPrefix("~/") ? Self.home + requested.dropFirst(1) : requested
        guard let entries = Self.tree[path] else { throw MacFolderError(code: "not_found", message: "") }
        if Self.protectedTrees.contains(path), !fullDisk { throw MacFolderError(code: "privacy", message: "") }
        let shown = entries
            .filter { hidden || !$0.hidden }
            .map { entry -> MacFolderListing.Entry in
                var entry = entry
                let full = (path == "/" ? "" : path) + "/" + entry.name
                if Self.protectedTrees.contains(full), !fullDisk {
                    entry.locked = .privacy
                }
                return entry
            }
        let parent: String? = path == "/" ? nil : (path as NSString).deletingLastPathComponent
        return MacFolderListing(path: path, parent: parent, home: Self.home, fullDisk: fullDisk, entries: shown)
    }

    private func refuseIfOff() throws {
        switch support {
        case .serves: break
        case .switchedOff: throw MacFolderError(code: "off", message: "")
        case .older: throw MacFolderError(code: "unknown_service", message: "")
        }
    }

    private static let day: Int64 = 86_400_000
    private static let now: Int64 = 1_796_400_000_000

    private static func folder(_ name: String, hidden: Bool = false, ago days: Int64 = 1) -> MacFolderListing.Entry {
        MacFolderListing.Entry(name: name, kind: .folder, modifiedMs: now - days * day, hidden: hidden)
    }

    private static func file(_ name: String, _ size: Int64, ago days: Int64 = 2) -> MacFolderListing.Entry {
        MacFolderListing.Entry(name: name, kind: .file, size: size, modifiedMs: now - days * day, hidden: name.hasPrefix("."))
    }

    /// Folders macOS protects: open only with Full Disk Access.
    static let protectedTrees: Set<String> = ["\(home)/Desktop", "\(home)/Documents", "\(home)/Downloads"]

    static let tree: [String: [MacFolderListing.Entry]] = [
        "/": [folder("Applications", ago: 9), folder("Library", ago: 30), folder("System", ago: 60), folder("Users", ago: 3)],
        "/Users": [folder("aziz", ago: 0), folder("Shared", ago: 40)],
        "/Users/Shared": [],
        home: [
            folder(".aws", hidden: true, ago: 20), folder(".config", hidden: true, ago: 2), folder(".oh-my-zsh", hidden: true, ago: 30),
            folder(".ssh", hidden: true, ago: 12),
            folder("Desktop", ago: 0), folder("Developer", ago: 0), folder("Documents", ago: 1), folder("Downloads", ago: 0),
            folder("Library", ago: 0), folder("Projects", ago: 3),
            file(".zshrc", 2_140, ago: 5), file("notes.md", 8_712, ago: 1),
        ],
        "\(home)/.oh-my-zsh": [folder("themes", ago: 30), file("oh-my-zsh.sh", 5_120, ago: 30)],
        "\(home)/.ssh": [file("config", 412, ago: 12), file("known_hosts", 2_906, ago: 12)],
        "\(home)/.config": [folder("git", ago: 2)],
        "\(home)/.config/git": [],
        "\(home)/.aws": [file("config", 96, ago: 20)],
        "\(home)/Library": [folder("Application Support", ago: 0), folder("Preferences", ago: 0)],
        "\(home)/Library/Application Support": [],
        "\(home)/Library/Preferences": [],
        "\(home)/.oh-my-zsh/themes": [],
        "\(home)/Developer": [folder("cmux", ago: 0), folder("cmux-next-ios", ago: 0), folder("dotfiles", ago: 14), folder("website", ago: 6)],
        "\(home)/Developer/cmux": [
            folder(".git", hidden: true, ago: 0), folder("Packages", ago: 0), folder("cmux-tui", ago: 0), folder("docs", ago: 1),
            file("README.md", 6_410, ago: 4), file("Package.swift", 3_022, ago: 0),
        ],
        "\(home)/Developer/cmux/Packages": [folder("iOS", ago: 0), folder("macOS", ago: 0)],
        "\(home)/Developer/cmux/Packages/iOS": [],
        "\(home)/Developer/cmux/Packages/macOS": [],
        "\(home)/Developer/cmux/cmux-tui": [folder("crates", ago: 0), file("Cargo.toml", 4_096, ago: 1)],
        "\(home)/Developer/cmux/cmux-tui/crates": [],
        "\(home)/Developer/cmux/docs": [file("start-here.md", 12_288, ago: 1)],
        "\(home)/Developer/cmux-next-ios": [folder("CmuxMobileKit", ago: 0), file("README.md", 3_310, ago: 2)],
        "\(home)/Developer/cmux-next-ios/CmuxMobileKit": [],
        "\(home)/Developer/dotfiles": [file("install.sh", 1_812, ago: 14)],
        "\(home)/Developer/website": [folder("src", ago: 6), file("package.json", 1_640, ago: 6)],
        "\(home)/Developer/website/src": [],
        "\(home)/Projects": [folder("budget-app", ago: 3), folder("photo-sorter", ago: 21)],
        "\(home)/Projects/budget-app": [file("main.py", 4_410, ago: 3)],
        "\(home)/Projects/photo-sorter": [file("sort.rs", 9_870, ago: 21)],
        "\(home)/Desktop": [file("Screenshot 2026-12-03.png", 482_113, ago: 1), folder("talk", ago: 2)],
        "\(home)/Desktop/talk": [],
        "\(home)/Documents": [folder("Taxes", ago: 30), file("plan.pages", 120_300, ago: 4)],
        "\(home)/Documents/Taxes": [],
        "\(home)/Downloads": [file("cmux.dmg", 98_220_120, ago: 0)],
    ]
}

extension MockWorkspaceCreationBackend: MacFolderBackend {
    public func folderSupport(on macID: String) -> MacFolderSupport { folderHost.support }

    public func folderStatus(on macID: String) async throws -> MacFolderStatus {
        try await folderLatency()
        return try folderHost.status(on: macID)
    }

    public func grantFolders(on macID: String, trigger: MacFolderGrantTrigger) async throws -> MacFolderStatus {
        try await folderLatency()
        return try folderHost.grant(on: macID, trigger: trigger)
    }

    public func revokeFolders(on macID: String) async throws {
        try folderHost.revoke(on: macID)
    }

    public func listFolder(_ path: String, hidden: Bool, on macID: String) async throws -> MacFolderListing {
        try await folderLatency()
        return try folderHost.list(path, hidden: hidden, on: macID)
    }

    /// A short wait, as a Mac's answer takes, so the loading state shows in captures.
    private func folderLatency() async throws {
        try await Task.sleep(for: folderHost.latency)
    }
}
#endif
