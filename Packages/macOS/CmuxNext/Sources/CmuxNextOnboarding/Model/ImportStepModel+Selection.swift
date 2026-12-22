public import CmuxNextBrowserImport
import Foundation

/// Derive the offered choices, consent list and import plan from the current scan.
extension ImportStepModel {
    // Some embedded apps also have Chromium profile subfolders. Exclude them
    // before auto-selection so every selected profile has a visible row.
    private static let embeddedAppNames: Set<String> = [
        "chatgpt", "chatgpt classic", "claude", "capy", "cursor", "discord", "slack",
        "visual studio code", "vs code", "code", "notion", "linear", "figma", "spotify",
        "obsidian", "windsurf", "codex", "electron",
    ]

    static func isSetupBrowser(_ browser: ImportBrowser, _: URL?) -> Bool {
        browser.listsForBookmarks && !embeddedAppNames.contains(browser.displayName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// The kinds every profile row is shown for.
    public static let offeredKinds: [ImportDataKind] = [.bookmarks, .history, .openTabs, .extensions, .cookies, .searchEngines]
    /// Offered unchecked: the search engine is one setting for every profile, and open tabs and
    /// extensions open a workspace per profile (its pages, its extensions' store pages), so each
    /// happens only when asked.
    public static let optInKinds: Set<ImportDataKind> = [.openTabs, .extensions, .searchEngines]

    /// The one line of checkboxes: passwords too when this build can save them.
    public var kindChoices: [ImportDataKind] { passwordStore ? Self.offeredKinds + [.passwords] : Self.offeredKinds }

    /// Profiles with something to bring, in detection order.
    public var profiles: [BrowserSourceProfile] {
        sources.flatMap { source in
            source.profiles.filter { profile in
                source.needsFullDiskAccess || profile.needsFullDiskAccess
                    || Self.offeredKinds.contains { profile.availability(of: $0).isImportable }
            }
        }
    }

    /// Browsers whose data macOS blocks until the user grants Full Disk Access.
    public var needsFullDiskAccess: Bool {
        sources.contains { $0.needsFullDiskAccess || $0.profiles.contains(where: \.needsFullDiskAccess) }
    }

    public func isSelected(_ profile: BrowserSourceProfile) -> Bool {
        guard selectedProfiles.contains(profile.id) else { return false }
        guard excludeBlockedProfiles else { return true }
        return !profile.needsFullDiskAccess && !sources.contains { $0.browser == profile.browser && $0.needsFullDiskAccess }
    }

    public var canEditSelection: Bool {
        guard !requestingAccess else { return false }
        switch phase {
        case .ready, .cancelled, .failed: return true
        default: return false
        }
    }

    /// The checked profiles and kinds; passwords only from profiles the
    /// user agreed to on the consent screen.
    public var plan: ImportPlan {
        ImportPlan(items: profiles.filter { isSelected($0) }.map { profile in
            ImportPlan.Item(profile: profile, kinds: passwordConsent.contains(profile.id) ? kinds : kinds.subtracting([.passwords]),
                            target: targets[profile.id])
        }, mergeTarget: mergeTarget, keepsHistoryInSync: keepsHistoryInSync && kinds.contains(.history))
    }

    /// Checked profiles with passwords to bring: the consent screen's list.
    public var passwordProfiles: [BrowserSourceProfile] {
        guard kinds.contains(.passwords) else { return [] }
        return profiles.filter { isSelected($0) && $0.availability(of: .passwords).isImportable }
    }

    /// The Keychain items macOS will ask about ("Microsoft Edge Safe Storage"), one per browser, in list order.
    public var passwordKeychainItems: [String] {
        var items: [String] = []
        for profile in passwordProfiles where !items.contains(profile.browser.safeStorageService ?? "") {
            if let service = profile.browser.safeStorageService { items.append(service) }
        }
        return items
    }

    /// Whether a Firefox profile is among them: its key is in the profile, not the Keychain.
    public var passwordsIncludeFirefox: Bool { passwordProfiles.contains { $0.browser.family == .firefox } }

    public var isConfirmingPasswords: Bool { phase == .confirmingPasswords }

    public var canStart: Bool {
        (canEditSelection && !plan.items.isEmpty) || (isConfirmingPasswords && !authorizing)
    }
}
