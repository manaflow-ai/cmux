import CmuxNextAgentIntegrations; public import CmuxNextPageContract
import AppKit
public import CmuxNextBrowserImport
public import CmuxNextDaemon
public import Foundation
import LocalAuthentication

/// What the tool window (Import from Browser, Computer Use setup) needs
/// from the app. The App implements it over the importer and the helper
/// app; `MockOnboardingServices` runs the window alone (tests).
@MainActor
public protocol OnboardingServices: AnyObject {
    // Import
    func detectBrowsers() async -> [BrowserSource]
    /// The staged, verified helper that answered the Safari import probe.
    var safariImportHelperURL: URL? { get }
    /// Check only the helper's access while macOS processes a drop in Settings.
    func canReadSafari(at directory: URL) async -> Bool
    func runImport(_ plan: ImportPlan, progress: @escaping @MainActor (ImportProgress) -> Void) async throws -> ImportSummary
    /// Whether this build can save imported passwords (the browser engine has the store).
    func canImportPasswords() async -> Bool
    /// The single confirmation before saved passwords are read: Touch ID or
    /// the Mac's password (LocalAuthentication). False when the person
    /// cancels or fails; nothing is read then.
    func authorizePasswordRead(reason: String) async -> Bool
    /// Opens a URL with the system (System Settings panes), in front.
    func openExternal(_ url: URL)
    /// Sign in to cmux (the onboarding Cloud screens): cmux.com's sign-in page in the browser.
    func signInToCmux()
    /// A cmux NEXT plan's checkout (`next_plus`, `next_pro`, `next_max`), or with nil the billing page,
    /// on cmux.com in the browser (the Pricing Wall and the Cloud screens).
    func openBilling(plan: String?)
    /// Import from Another Browser… (cx-d0d.65): the browser's export steps,
    /// then the files it exported, into `profile` (nil: the default profile).
    /// Reads no browser's own data, so it works where detection finds nothing.
    func importFromFiles(into profile: String?)
    /// Browsers on this Mac whose profile folder cmux has no grant for yet;
    /// listed by name only, nothing inside is read. Empty when import reads
    /// folders without a grant.
    func browsersAwaitingAccess() async -> [ImportBrowser]
    /// The open panel at `browser`'s profile folder: true once the person
    /// picked that folder (kept as a security-scoped bookmark).
    func requestFolderAccess(for browser: ImportBrowser) async -> Bool
    /// The profile folder a grant for `browser` must pick (the explainer names it).
    func accessFolder(for browser: ImportBrowser) -> URL?
    /// Import Passwords from CSV… into `profile` (nil: the default profile):
    /// the person's own export, no Keychain.
    func importPasswordsFromCSV(into profile: String?)
    /// The cmux browser profiles an import row can go into instead of its
    /// own new profile, in display order.
    func importTargets() async -> [ImportTargetChoice]
    /// Sources an earlier import put into another cmux profile than their
    /// own (`BrowserSourceProfile.id` to that profile's id): the row starts there.
    func earlierImportTargets() async -> [String: String]

    // Computer use
    /// The helper app's grants, or nil when this build has no computer use.
    var computerUsePermissions: (any ComputerUsePermissionSource)? { get }

    // Agents
    /// The installed agent CLIs and their sign-ins, or nil when this app has no acpmux.
    var agentSignIns: (any AgentSignInSource)? { get }

    // Make cmux Yours
    /// The first run's choices (how the person works, density, background), or nil when this app has no settings owner.
    var firstRunChoices: (any FirstRunChoicesSource)? { get }
    /// Make cmux Yours' split: this install's bundle and its walk records, or nil when this app logs none
    /// (default: this Mac's log file, `IntroWalkSplitLog.defaultFile`).
    var introWalkSplit: (any IntroWalkSplitSource)? { get }
    /// Asks macOS for notification permission now, when the person selects banners.
    func requestNotificationPermission()
}

public extension OnboardingServices {
    var safariImportHelperURL: URL? { nil }
    func canReadSafari(at directory: URL) async -> Bool { false }
    var computerUsePermissions: (any ComputerUsePermissionSource)? { nil }
    var agentSignIns: (any AgentSignInSource)? { nil }
    var firstRunChoices: (any FirstRunChoicesSource)? { nil }
    var introWalkSplit: (any IntroWalkSplitSource)? { IntroWalkSplitLog() }
    func requestNotificationPermission() {}
    func canImportPasswords() async -> Bool { false }
    func importFromFiles(into profile: String?) {}
    func signInToCmux() {}
    func openBilling(plan: String?) {}
    func browsersAwaitingAccess() async -> [ImportBrowser] { [] }
    func requestFolderAccess(for browser: ImportBrowser) async -> Bool { false }
    func accessFolder(for browser: ImportBrowser) -> URL? { nil }
    func importPasswordsFromCSV(into profile: String?) {}
    func importTargets() async -> [ImportTargetChoice] { [] }
    func earlierImportTargets() async -> [String: String] { [:] }
    /// Touch ID, or the Mac's password where there is none. Only a Mac with no login password at all goes on without it;
    /// any other failure stops the import, since an "Always Allow" on the Keychain prompt means no prompt follows.
    func authorizePasswordRead(reason: String) async -> Bool {
        let context = LAContext()
        var unavailable: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &unavailable) else {
            return unavailable?.domain == LAErrorDomain && unavailable?.code == LAError.Code.passcodeNotSet.rawValue
        }
        // keychain-prompt: consent
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
    }
}

/// Deduplicated local project folders discovered at launch or accepted from cmux Classic migration.
@MainActor
public struct ClassicProjectFolders {
    private static let classicFoldersKey = "classicImportedProjectFolders"
    public var defaults: UserDefaults?
    public private(set) var folders: [String] = []

    public init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
    }

    public mutating func addScanned(_ scanned: [String]) {
        add(scanned + (defaults?.stringArray(forKey: Self.classicFoldersKey) ?? []))
    }

    public mutating func remember(in plan: ClassicMigrationPlan) {
        let paths = plan.workspaces.filter { $0.remote == nil && $0.cloudVM == nil }.flatMap { workspace in
            [workspace.workingDirectory] + workspace.layout.tabs.compactMap(\.workingDirectory)
        }
        guard !paths.isEmpty else { return }
        var seen = Set<String>()
        let saved = defaults?.stringArray(forKey: Self.classicFoldersKey) ?? []
        let combined = (saved + paths).filter { seen.insert($0).inserted }
        defaults?.set(combined, forKey: Self.classicFoldersKey)
        add(combined)
    }

    public mutating func add(_ paths: [String]) {
        var seen = Set(folders)
        folders += paths.compactMap { path in
            let normalized = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
            return seen.insert(normalized).inserted ? normalized : nil
        }
    }
}

/// A cmux browser profile an import row can go into.
public struct ImportTargetChoice: Sendable, Equatable {
    public var id: String
    public var name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// System Settings deep links.
public extension URL {
    /// Privacy & Security > Full Disk Access.
    /// (A literal a test parses; /dev/null stands in rather than a trap.)
    static let systemSettingsFullDiskAccess = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")
        ?? URL(fileURLWithPath: "/dev/null")
}
