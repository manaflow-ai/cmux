public import CmuxNextBrowserImport
import Foundation

/// User-facing onboarding text (Localizable.xcstrings in this module).
enum OnboardingStrings {
    static var importButton: String { String(localized: "onboarding.button.import", defaultValue: "Import", bundle: .localizedModule) }
    static var skip: String { String(localized: "onboarding.button.skip", defaultValue: "Skip", bundle: .localizedModule) }
    static var done: String { String(localized: "onboarding.button.done", defaultValue: "Done", bundle: .localizedModule) }

    // Import
    static var importTitle: String { String(localized: "onboarding.import.title2", defaultValue: "Import from Browsers", bundle: .localizedModule) }
    static var detecting: String { String(localized: "onboarding.import.detecting", defaultValue: "Looking for browsers…", bundle: .localizedModule) }
    static var findBrowsers: String { String(localized: "onboarding.import.findBrowsers", defaultValue: "Find Browsers", bundle: .localizedModule) }
    /// Where the browser list goes before Find Browsers ran (as short as "Looking for browsers…").
    static var notSearched: String { String(localized: "onboarding.import.notSearched", defaultValue: "Not looked for yet.", bundle: .localizedModule) }
    /// The way in from the files a browser exports (cx-d0d.65), under the list.
    static var importFromFiles: String {
        String(localized: "onboarding.import.fromFiles", defaultValue: "Import from Another Browser…", bundle: .localizedModule)
    }
    static var noBrowsers: String { String(localized: "onboarding.import.none", defaultValue: "No other browsers found on this Mac.", bundle: .localizedModule) }
    /// The Full Disk Access list's name, in the drag panel's line.
    static var fullDiskAccessGrant: String {
        String(localized: "onboarding.import.fda.grant", defaultValue: "Full Disk Access", bundle: .localizedModule)
    }
    /// The drag panel's last line: the grant is the helper's, so turning it on never quits cmux.
    static var fullDiskAccessHelperRestarts: String {
        String(localized: "onboarding.import.fda.helperRestarts",
               defaultValue: "Turning it on restarts only this small helper, not cmux. Your import continues where you left it.",
               bundle: .localizedModule)
    }
    static var fullDiskAccessSubtitle: String { String(localized: "onboarding.import.fda.subtitle", defaultValue: "Needs Full Disk Access", bundle: .localizedModule) }
    static var openSystemSettings: String { String(localized: "onboarding.button.openSystemSettings", defaultValue: "Open System Settings", bundle: .localizedModule) }

    static var importWaiting: String { String(localized: "onboarding.import.waiting", defaultValue: "Waiting", bundle: .localizedModule) }
    static var importRowFailed: String { String(localized: "onboarding.import.rowFailed", defaultValue: "Couldn’t read", bundle: .localizedModule) }
    static var importedNothing: String {
        String(localized: "onboarding.import.importedNothing", defaultValue: "Done. These profiles had nothing new to bring.", bundle: .localizedModule)
    }
    static var importSomeFailed: String {
        String(localized: "onboarding.import.someFailed", defaultValue: "Some profiles couldn’t be read; hover one for why.", bundle: .localizedModule)
    }
    /// "Imported: Bookmarks 1,204 · History 8,311".
    static func imported(_ counts: String) -> String {
        String(format: String(localized: "onboarding.import.imported", defaultValue: "Imported: %@", bundle: .localizedModule), counts)
    }
    static var back: String { String(localized: "onboarding.button.back", defaultValue: "Back", bundle: .localizedModule) }
    static var importWithoutPasswords: String {
        String(localized: "onboarding.button.importWithoutPasswords", defaultValue: "Import Without Passwords", bundle: .localizedModule)
    }
    /// Only Firefox profiles chosen: no Keychain item to allow.
    static var passwordsFirefoxOnly: String {
        String(localized: "onboarding.passwords.firefoxOnly",
               defaultValue: "Import asks you to confirm with Touch ID or your password. Firefox keeps its key in the profile, so macOS asks for no Keychain item. If a Firefox profile has a primary password, cmux asks for it once and does not keep it.",
               bundle: .localizedModule)
    }
    /// Follows the Keychain paragraph when the choice mixes Chromium browsers and Firefox.
    static var passwordsFirefoxPrimary: String {
        String(localized: "onboarding.passwords.firefoxPrimary",
               defaultValue: "If a Firefox profile has a primary password, cmux asks for it once and does not keep it.", bundle: .localizedModule)
    }
    /// macOS shows it as “cmux is trying to …” in the Touch ID sheet.
    static var passwordsAuthReason: String {
        String(localized: "onboarding.passwords.authReason", defaultValue: "import saved passwords from your other browsers", bundle: .localizedModule)
    }
    static var passwordsAuthDenied: String {
        // retry-prompt-ok: password import needs the person's authentication
        String(localized: "onboarding.passwords.authDenied",
               defaultValue: "Nothing was read: the confirmation didn’t finish. Click Begin Importing to try again, or import without passwords.",
               bundle: .localizedModule)
    }
    /// "Already saved with a different password: 2. cmux kept the saved password."
    static func passwordsConflicts(_ count: String) -> String {
        String(format: String(localized: "onboarding.import.passwordsConflicts",
                              defaultValue: "Already saved with a different password: %@. cmux kept the saved password.",
                              bundle: .localizedModule), count)
    }
    /// The finished line's password counts, counts only: skipped (other than conflicts), then
    /// differing passwords that were kept. Empty when there is neither.
    static func passwordsSummary(_ reports: [PasswordImportReport]) -> String {
        let skipped = reports.reduce(0) { $0 + $1.notImportedOtherThanConflicts }
        let conflicts = reports.reduce(0) { $0 + $1.conflicts }
        var parts: [String] = []
        if skipped > 0 { parts.append(passwordsSkipped(skipped.formatted(.number))) }
        if conflicts > 0 { parts.append(passwordsConflicts(conflicts.formatted(.number))) }
        return parts.joined(separator: " ")
    }
    /// "Passwords skipped: 9" (already saved, or not a web sign-in).
    static func passwordsSkipped(_ count: String) -> String {
        String(format: String(localized: "onboarding.import.passwordsSkipped", defaultValue: "Passwords skipped: %@", bundle: .localizedModule), count)
    }
    static var passwordsNotRead: String {
        String(localized: "onboarding.import.passwordsNotRead",
               defaultValue: "Some passwords weren’t imported: macOS didn’t allow the key, or the file couldn’t be read.", bundle: .localizedModule)
    }
    /// The row menu's first item: the source's own new cmux profile, with its name, color and picture.
    static var newMatchingProfile: String {
        String(localized: "onboarding.import.target.new", defaultValue: "New Profile", bundle: .localizedModule)
    }
    /// The checkbox under the kinds: imported history keeps following the other browser.
    static var keepHistoryInSync: String {
        String(localized: "onboarding.import.keepInSync", defaultValue: "Keep history in sync", bundle: .localizedModule)
    }
    static var keepHistoryInSyncHelp: String {
        String(localized: "onboarding.import.keepInSync.help",
               defaultValue: "New pages you visit in these browsers show up in cmux too. Everything stays on this Mac.", bundle: .localizedModule)
    }
    /// The row menu's accessibility label.
    static var importInto: String { String(localized: "onboarding.import.target.label", defaultValue: "Import Into", bundle: .localizedModule) }
    static func kind(_ kind: ImportDataKind) -> String {
        switch kind {
        case .bookmarks: String(localized: "onboarding.kind.bookmarks", defaultValue: "Bookmarks", bundle: .localizedModule)
        case .history: String(localized: "onboarding.kind.history", defaultValue: "History", bundle: .localizedModule)
        case .cookies: String(localized: "onboarding.kind.signIns", defaultValue: "Sign-ins", bundle: .localizedModule)
        case .openTabs: String(localized: "onboarding.kind.openTabs", defaultValue: "Open Tabs", bundle: .localizedModule)
        case .extensions: String(localized: "onboarding.kind.extensions", defaultValue: "Extensions", bundle: .localizedModule)
        case .passwords: String(localized: "onboarding.kind.passwords", defaultValue: "Passwords", bundle: .localizedModule)
        case .searchEngines: String(localized: "onboarding.kind.searchEngine", defaultValue: "Search Engine", bundle: .localizedModule)
        }
    }

    /// The workspace an import of extensions opens; `source`: "Google Chrome · Work".
    static func extensionsWorkspace(_ source: String) -> String {
        String(format: String(localized: "onboarding.import.extensionsWorkspace", defaultValue: "Extensions from %@", bundle: .localizedModule), source)
    }

    /// "Google Chrome · Work" (Safari and one-profile browsers: the browser name).
    static func profileName(_ profile: BrowserSourceProfile) -> String {
        profile.directoryName.isEmpty || profile.browser.family == .safari || profile.browser.family.isPrivateStore
            ? profile.browser.displayName : "\(profile.browser.displayName) · \(profile.displayName)"
    }
}

public extension Optional where Wrapped == ImportCounts {
    /// Remove Imported Browser Data's toast: what went, by kind ("History 8,311 · Bookmarks 204"), or (nil) that it failed.
    func removalText(profile: String) -> String {
        guard let counts = self else {
            return String(localized: "onboarding.import.removed.failed", defaultValue: "Couldn’t remove the data imported into \(profile).",
                          bundle: .localizedModule)
        }
        let line = ImportCountsText.line(counts)
        guard !line.isEmpty else {
            return String(localized: "onboarding.import.removed.none", defaultValue: "Nothing imported into \(profile).", bundle: .localizedModule)
        }
        return String(localized: "onboarding.import.removed", defaultValue: "Removed from \(profile): \(line). Sign-ins and passwords stay.",
                      bundle: .localizedModule)
    }
}

/// "Bookmarks 204 · History 8,311": what came over, by kind (counts only, never which sites).
enum ImportCountsText {
    static func line(_ counts: ImportCounts) -> String {
        let values: [(ImportDataKind, Int)] = [(.bookmarks, counts.bookmarks), (.history, counts.history),
                                               (.openTabs, counts.openTabs), (.extensions, counts.extensions), (.cookies, counts.cookies),
                                               (.passwords, counts.passwords)]
        // One default engine per profile: its name alone says it came over.
        let engine = counts.searchEngines > 0 ? [OnboardingStrings.kind(.searchEngines)] : []
        return (values.filter { $0.1 > 0 }.map { "\(OnboardingStrings.kind($0.0)) \($0.1.formatted(.number))" } + engine)
            .joined(separator: " · ")
    }
}
