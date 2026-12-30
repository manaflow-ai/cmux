public import CmuxNextBrowserImport
public import CmuxNextDesignTokens
public import CmuxNextImportSuggestions
public import Foundation

/// What the cards need from the App, which owns the importer's stores: the
/// same import run the Import from Browser window uses, what was imported
/// before, and Settings at a page route.
@MainActor
public struct ImportCardsHost {
    /// Runs one plan through the App's importer (cookies into the profile's Chromium store,
    /// history and bookmarks into its stores) with the job's Keychain reads, reporting progress
    /// on the main actor.
    public var runImport: (ImportPlan, any SafeStorageKeyProviding, @escaping @MainActor (ImportProgress) -> Void) async throws -> ImportSummary
    /// The browser profiles imported before (`ImportSourceRecord.sourceKey`, `chrome/Default`).
    public var importedProfiles: () async -> Set<String>
    /// Opens Settings at a page route (`#/settings/import`).
    public var openSettings: (String) -> Void
    /// Runs Import Workspaces from Classic cmux, the same run as the `workspace.importClassic`
    /// action: its own preview and confirmation, the migration ledger (so nothing comes over
    /// twice) and its toast. Reports the share of classic workspaces handled, 0...1, on the main
    /// actor. Returns how many workspaces this run opened, nil when the person declined the preview.
    public var importClassic: (@escaping @MainActor (Double) -> Void) async throws -> Int?
    /// What Classic file metadata and the accepted-import ledger say is available.
    public var classicAvailability: () async -> ClassicImportAvailability
    /// The app's bundled `cmux` (`BundledExecutable.cli`), which runs `cmux import` (another cmux
    /// install's settings and setup: `ImportSuggestionsCenter+Installs`); nil when this build has none.
    public var cli: () async -> URL?
    /// Outcome of requesting browser folder access and resolving the browser's live source.
    public enum BrowserSourcePreparation: Sendable {
        case ready(BrowserSource)
        case failed(ImportJob.Failure)
    }

    /// Requests folder access if needed and resolves `browser`'s live source for a browser import job.
    public var prepareBrowserSource: (ImportBrowser) async -> BrowserSourcePreparation
    /// Presents native confirmation dialogs and import-offer toasts without coupling to `CmuxNextDesign`.
    public var modalHost: ModalPresentationHost

    public init(runImport: @escaping (ImportPlan, any SafeStorageKeyProviding, @escaping @MainActor (ImportProgress) -> Void) async throws -> ImportSummary,
                importedProfiles: @escaping () async -> Set<String>,
                openSettings: @escaping (String) -> Void,
                importClassic: @escaping (@escaping @MainActor (Double) -> Void) async throws -> Int?,
                classicAvailability: @escaping () async -> ClassicImportAvailability,
                cli: @escaping () async -> URL? = ImportCardsHost.noCLI,
                prepareBrowserSource: @escaping (ImportBrowser) async -> BrowserSourcePreparation = ImportCardsHost.noBrowserSource,
                modalHost: ModalPresentationHost = .noop) {
        self.runImport = runImport
        self.importedProfiles = importedProfiles
        self.openSettings = openSettings
        self.importClassic = importClassic
        self.classicAvailability = classicAvailability
        self.cli = cli
        self.prepareBrowserSource = prepareBrowserSource
        self.modalHost = modalHost
    }

    /// No bundled `cmux` (tests): the other-install rows and the first-launch offer stay off. A named function,
    /// not a closure literal, as the default (an async closure default argument can abort: crash-elimination.md).
    @Sendable public static func noCLI() async -> URL? { nil }

    /// No live browser folder access (tests). Named function (never an async closure literal default).
    @Sendable public static func noBrowserSource(_ browser: ImportBrowser) async -> BrowserSourcePreparation { .failed(.sourceGone) }
}
