import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// A test's own `UserDefaults` suite that leaves no plist behind in `~/Library/Preferences`.
///
/// `UserDefaults(suiteName:)` writes `~/Library/Preferences/<name>.plist` on the first write, and
/// `removePersistentDomain(forName:)` empties that file but does not delete it, so a suite no test
/// removed leaks one file per run (about 122,000 on one signing Mac, 2026-12-16). Use
/// `UserDefaults(testSuiteName:)`: it makes the suite as before and records its name; when the test
/// process exits, every recorded suite domain is removed and its plist deleted.
/// `scripts/check-test-defaults-leak.py` fails CI for a test that calls `UserDefaults(suiteName:)`.
/// This file is the same in each package whose tests cannot import `CmuxNextTestSupport`.
extension UserDefaults {
    convenience init?(testSuiteName suiteName: String) {
        TestDefaults.removeAtExit(suiteName)
        self.init(suiteName: suiteName)
    }
}

enum TestDefaults {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var names: Set<String> = []
    private nonisolated(unsafe) static var registeredExitHandler = false

    /// Records `suiteName` so its domain and plist are removed when the test process exits.
    @discardableResult
    static func removeAtExit(_ suiteName: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        names.insert(suiteName)
        if !registeredExitHandler {
            registeredExitHandler = true
            atexit { TestDefaults.removeAll() }
        }
        return suiteName
    }

    /// Removes the suite domain and deletes its plist now.
    static func remove(_ suiteName: String) {
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        #if canImport(Darwin)
        CFPreferencesAppSynchronize(suiteName as CFString)
        unlink(preferencesDirectory + "/" + suiteName + ".plist")
        #endif
    }

    private static func removeAll() {
        lock.lock()
        let pending = names
        names = []
        lock.unlock()
        for suiteName in pending {
            remove(suiteName)
        }
    }

    /// The real user preferences folder, where cfprefsd writes suites, whatever `HOME` says.
    private static let preferencesDirectory: String = {
        #if canImport(Darwin)
        if let entry = getpwuid(getuid()), let home = entry.pointee.pw_dir {
            return String(cString: home) + "/Library/Preferences"
        }
        #endif
        return NSHomeDirectory() + "/Library/Preferences"
    }()
}
