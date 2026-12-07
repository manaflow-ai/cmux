#if os(iOS)
import Foundation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "tabs")

/// Where `NativeBrowserTabs` keeps what it remembers between launches: the pages shown on this
/// iPhone, the tabs whose first placement was decided, and the Macs it has listed tabs of.
///
/// They were three values in `UserDefaults`, each written whole and at once when one tab changed.
/// Two of them grow with the Macs' open browser tabs. On an iPhone 17 Pro Max whose Mac had over
/// 3,000 browser tabs (2026-12-07) the placed list, 2,000 strings and 143 KB, was written 1,291
/// times in 21 s while the Workspaces list scrolled: 3 ms of the main thread each (49 ms at
/// worst), and the preferences daemon rewrote the whole 611 KB preferences file each time, at a
/// third of a core. The app keeps them in one file now, encoded and written off the main thread,
/// no more often than `pace`. Tests and demos keep them in a `UserDefaults` of their own, where a
/// second store on the same one reads at once what the first wrote.
struct NativeBrowserTabsDisk: Sendable {
    struct Saved: Codable, Equatable, Sendable {
        var entries: [String: NativeBrowserTabs.Entry] = [:]
        /// The placed tabs, the one not seen for longest first.
        var placed: [String] = []
        var seededMacs: [String] = []
    }

    /// What the store holds at one moment. Copied by value to the writer: nothing is encoded or
    /// sorted on the main thread.
    struct Snapshot: Sendable {
        var entries: [String: NativeBrowserTabs.Entry]
        var placedSeen: [String: UInt64]
        var seededMacs: Set<String>

        var saved: Saved {
            Saved(entries: entries, placed: placedSeen.sorted { $0.value < $1.value }.map(\.key), seededMacs: seededMacs.sorted())
        }
    }

    /// What was saved, and whether it still has to be written here (`unsaved`: it came from where
    /// an older build kept it).
    var load: @Sendable () -> (saved: Saved, unsaved: Bool)
    /// Writes it whole. False when it could not be written.
    var save: @Sendable (Saved) -> Bool
    /// Called on the main thread after a write that succeeded.
    var wrote: @Sendable () -> Void = {}
    /// The least time between two writes, which then run off the main thread. Nil: each change is
    /// written at once, where it was made.
    var pace: Duration?

    static let entriesKey = "cmuxMobile.browser.nativeTabs"
    static let placedKey = "cmuxMobile.browser.placedTabs"
    static let seededKey = "cmuxMobile.browser.placedMacs"

    /// Three values in `defaults`, as every build kept them before the file.
    static func defaults(_ defaults: UserDefaults) -> NativeBrowserTabsDisk {
        nonisolated(unsafe) let defaults = defaults // UserDefaults is thread-safe
        return NativeBrowserTabsDisk(
            load: { (read(defaults), false) },
            save: { saved in
                if saved.entries.isEmpty {
                    defaults.removeObject(forKey: entriesKey)
                } else if let data = try? JSONEncoder().encode(saved.entries) {
                    defaults.set(data, forKey: entriesKey)
                }
                defaults.set(saved.placed, forKey: placedKey)
                defaults.set(saved.seededMacs, forKey: seededKey)
                return true
            },
            pace: nil)
    }

    /// One file at `url`. The first launch with it takes what an older build left in `older`, and
    /// removes it from there once the file holds it: the preferences file is small again, and an
    /// older build installed over this one finds no Mac it has listed, so it leaves every open tab
    /// where it is instead of placing each one again.
    static func file(_ url: URL, olderIn older: UserDefaults, pace: Duration = .seconds(2)) -> NativeBrowserTabsDisk {
        nonisolated(unsafe) let older = older // UserDefaults is thread-safe
        return NativeBrowserTabsDisk(
            load: {
                guard let data = try? Data(contentsOf: url) else {
                    let saved = read(older)
                    return (saved, saved != Saved())
                }
                guard let saved = try? PropertyListDecoder().decode(Saved.self, from: data) else {
                    // Nothing to fall back on: every Mac is listed as if for the first time, so its
                    // open tabs stay where they are.
                    log.error("browser tabs file unreadable (\(data.count, privacy: .public) bytes): starting empty")
                    return (Saved(), false)
                }
                return (saved, false)
            },
            save: { saved in
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                do {
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try encoder.encode(saved).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                } catch {
                    log.error("browser tabs file not written: \(error.localizedDescription, privacy: .public)")
                    return false
                }
                return true
            },
            // On the main thread: a change of the preferences is told to its observers where it is made.
            wrote: {
                for key in [entriesKey, placedKey, seededKey] where older.object(forKey: key) != nil {
                    older.removeObject(forKey: key)
                }
            },
            pace: pace)
    }

    /// The app's file.
    static var standardURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appending(path: "BrowserTabs", directoryHint: .isDirectory).appending(path: "tabs.plist")
    }

    private static func read(_ defaults: UserDefaults) -> Saved {
        let entries = defaults.data(forKey: entriesKey).flatMap { try? JSONDecoder().decode([String: NativeBrowserTabs.Entry].self, from: $0) }
        return Saved(entries: entries ?? [:], placed: defaults.stringArray(forKey: placedKey) ?? [],
                     seededMacs: defaults.stringArray(forKey: seededKey) ?? [])
    }
}
#endif
