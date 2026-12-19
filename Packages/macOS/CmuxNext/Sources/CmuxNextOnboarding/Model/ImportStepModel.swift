public import CmuxNextBrowserImport
import CmuxNextWakeups
import Foundation
public import Observation

/// Import step: detect browsers, check the profiles to bring and which of
/// bookmarks, history, sign-ins (cookies) and passwords. A browser whose
/// profile folder cmux has no grant for is listed by name. Setup opens the
/// macOS panel directly. Other flows explain the grant first. This step
/// reads only granted folders (the bookmark and cookie importers outside
/// onboarding still detect directly). With passwords
/// checked, Import first shows the Keychain explainer (`confirmingPasswords`):
/// one line naming the Keychain item macOS will ask about, and nothing is
/// read until Begin Importing. Import then runs it in place, row
/// by row, then says what came over; Continue never waits for it, and an
/// import still running keeps going (off the main thread, cancellable)
/// after the window moves on. Each source profile becomes its own cmux
/// browser profile.
@MainActor
@Observable
public final class ImportStepModel {
    public enum Phase: Equatable {
        case idle
        case detecting
        case ready
        /// Explaining the folder grant for one browser, before the open panel.
        case explainingAccess(ImportBrowser)
        /// Waiting for the user to agree to the password import (or skip it).
        case confirmingPasswords
        case importing(ImportProgress?)
        case finished(ImportSummary)
        case cancelled
        case failed(String)
    }

    /// One profile row: checked or not, then waiting, reading `kind`,
    /// done with its counts, or failed.
    public enum RowState: Equatable {
        case idle
        case waiting
        case importing(ImportDataKind?, ImportCounts)
        case done(ImportCounts)
        case failed(String)
    }

    public private(set) var phase: Phase = .idle
    public private(set) var sources: [BrowserSource] = []
    /// Browsers on this Mac whose profile folder has no grant yet (nothing in it was read).
    public private(set) var awaitingAccess: [ImportBrowser] = []
    /// A browser folder panel is open.
    public private(set) var requestingAccess = false
    /// The last open panel ended without the browser's folder.
    public private(set) var accessNotGranted = false
    /// Selected profile ids (`BrowserSourceProfile.id`).
    public private(set) var selectedProfiles: Set<String> = []
    /// What to bring from every selected profile.
    public private(set) var kinds: Set<ImportDataKind> = Set(ImportStepModel.offeredKinds)
        .subtracting(ImportStepModel.optInKinds)
    /// The kinds a caller opened the step on (the cookie import card: cookies
    /// only); detection then leaves passwords unchecked unless they are among them.
    @ObservationIgnored private var presetKinds: Set<ImportDataKind>?
    /// The cmux browser profile every source goes into (the cookie import
    /// card: the profile of the tab that showed it); nil makes one new
    /// profile per source.
    public private(set) var mergeTarget: String?
    /// The cmux profiles a row can go into (each row's menu); empty hides the menu.
    public private(set) var targetChoices: [ImportTargetChoice] = []
    /// Keep in Sync: each imported profile's history is read again whenever
    /// its browser writes it (off until the person checks it).
    public private(set) var keepsHistoryInSync = false
    /// Rows going into an existing cmux profile (`BrowserSourceProfile.id`
    /// to profile id); the rest get their own matching profile.
    public private(set) var targets: [String: String] = [:]
    @ObservationIgnored private let services: any OnboardingServices
    /// The first-run picker only offers installed browsers.
    @ObservationIgnored var browserFilter: ((ImportBrowser, URL?) -> Bool)?
    @ObservationIgnored private var task: Task<Void, Never>?; @ObservationIgnored private var importRunID = 0
    /// The plan being run, and each started row's count so far (progress
    /// counts are cumulative over the plan; a row's first report is its base).
    @ObservationIgnored private var running: ImportPlan?
    @ObservationIgnored private var bases: [String: ImportCounts] = [:]
    public private(set) var rowCounts: [String: ImportCounts] = [:]
    /// When the last import or consent screen started (a second click on Import must not also skip the step or the consent).
    @ObservationIgnored private var startedAt: ContinuousClock.Instant?

    /// True just after Import was clicked: the same click repeated (a double
    /// click, a held Return) is not a Continue.
    public var justStarted: Bool {
        guard isImporting || isConfirmingPasswords, let startedAt else { return false }
        return ContinuousClock.now - startedAt < .milliseconds(600)
    }
    /// Whether this build can save passwords (asked once, after detection).
    public private(set) var passwordStore = false
    /// Profiles whose passwords the user agreed to import, on the consent screen.
    public private(set) var passwordConsent: Set<String> = []

    /// Setup keeps the list in place behind the panel. Other import surfaces
    /// still use the explainer and its separate Continue action.
    public func askAccess(_ browser: ImportBrowser, showExplainer: Bool = true) {
        guard !requestingAccess, canEditSelection || isFinished, awaitingAccess.contains(browser) else { return }
        accessNotGranted = false
        guard showExplainer else {
            openAccessPanel(for: browser)
            return
        }
        accessReturnPhase = phase
        phase = .explainingAccess(browser)
    }

    /// Where Cancel on the explainer returns: the list, or a finished import's summary.
    private var accessReturnPhase: Phase = .ready

    /// The progress bar over the explainers: allow access is half way, the
    /// Keychain explainer three quarters (find browsers, then import, around them).
    public var explainerProgress: Double? {
        if explainingAccess != nil { return 0.5 }
        return isConfirmingPasswords ? 0.75 : nil
    }

    /// Cancel on the explainer: back to the list, or to the finished import it came from.
    public func cancelAccess() {
        guard explainingAccess != nil else { return }
        accessRequest += 1
        requestingAccess = false
        accessNotGranted = false
        phase = accessReturnPhase
        accessReturnPhase = .ready
    }

    /// Continue on the explainer: the open panel at the browser's folder; a
    /// grant looks for browsers again, so its profiles join the list.
    public func continueAccess() {
        guard let browser = explainingAccess, !requestingAccess else { return }
        openAccessPanel(for: browser)
    }

    private func openAccessPanel(for browser: ImportBrowser) {
        requestingAccess = true
        accessNotGranted = false
        accessRequest += 1
        let request = accessRequest
        task = Task { [weak self, services] in
            let granted = await services.requestFolderAccess(for: browser)
            guard let self, self.accessRequest == request else { return }
            self.requestingAccess = false
            if granted {
                self.redetect()
            } else if self.explainingAccess == browser {
                self.accessNotGranted = true
            }
        }
    }

    /// The folder a grant for `browser` must pick.
    func folderPath(_ browser: ImportBrowser) -> URL? { services.accessFolder(for: browser) }

    /// The browser the grant explainer is up for.
    public var explainingAccess: ImportBrowser? {
        if case .explainingAccess(let browser) = phase { browser } else { nil }
    }

    /// Which open panel may still act: Cancel and a new panel move it on.
    @ObservationIgnored private var accessRequest = 0

    private var isFinished: Bool {
        if case .finished = phase { true } else { false }
    }

    /// Import Passwords from CSV…: shown when a listed profile has saved
    /// passwords this build cannot read (export only), the Keychain
    /// confirmation did not finish, or an import could not read them. The
    /// CSV is the browser's own export and needs no Keychain.
    public var offersPasswordCSV: Bool {
        let exportOnly = profiles.contains {
            if case .unsupported = $0.availability(of: .passwords) { true } else { false }
        }
        switch phase {
        case .idle, .detecting, .importing, .explainingAccess: return false
        case .confirmingPasswords: return authorizationDenied
        case .finished(let summary): return exportOnly || summary.batches.contains { $0.passwordError != nil }
        case .ready, .cancelled, .failed: return exportOnly
        }
    }

    public func importPasswordsFromCSV() { services.importPasswordsFromCSV(into: mergeTarget) }

    /// The kinds every profile row is shown for.
    public static let offeredKinds: [ImportDataKind] = [.bookmarks, .history, .openTabs, .extensions, .cookies, .searchEngines]
    /// Offered unchecked: the search engine is one setting for every profile, and open tabs and
    /// extensions open a workspace per profile (its pages, its extensions' store pages), so each
    /// happens only when asked.
    public static let optInKinds: Set<ImportDataKind> = [.openTabs, .extensions, .searchEngines]

    /// The one line of checkboxes: passwords too when this build can save them.
    public var kindChoices: [ImportDataKind] { passwordStore ? Self.offeredKinds + [.passwords] : Self.offeredKinds }

    init(services: any OnboardingServices) {
        self.services = services
    }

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

    /// Finds the browsers once, when the person opens Import from Browser or
    /// asks to check again. Detection reads other apps' data (Safari's files,
    /// each Chromium `Local State`), which macOS guards with a privacy prompt
    /// (LAUNCH-NO-TCC-PROMPTS); the tool itself is an explicit import request,
    /// so opening it is the point at which that work may begin. `redetect()`
    /// is Check again.
    public func detect() {
        guard phase == .idle else { return }
        redetect()
    }

    /// Authentication and the Settings list refresh can outlast the drag.
    /// Probe only Safari until it is readable, then refresh the picker once.
    func waitForSafariAccess(
        delays: [Duration] = [.milliseconds(350), .seconds(1), .seconds(2), .seconds(4), .seconds(6), .seconds(8), .seconds(10)]
    ) async -> Bool {
        guard let directory = profiles.first(where: { $0.browser == .safari })?.path,
              let helper = services.safariImportHelperURL else { return false }
        for delay in delays {
            if delay > .zero {
                // concurrency-allow: bounded retries after a helper drop while macOS completes the grant.
                var backoff = Backoff(initial: delay, maximum: delay, jitter: 0)
                do { try await backoff.wait(owner: "onboarding.safari.grant") } catch { return false }
            }
            guard !Task.isCancelled, phase == .ready, !requestingAccess, needsFullDiskAccess,
                  services.safariImportHelperURL == helper else { return false }
            guard await services.canReadSafari(at: directory) else { continue }
            guard !Task.isCancelled, services.safariImportHelperURL == helper else { return false }
            if await recheckSafariAccess() { return true }
        }
        return false
    }

    /// A drop only tells us that a destination accepted the drag. Wait for the
    /// same authenticated scan used by the picker before leaving Settings.
    func recheckSafariAccess() async -> Bool {
        guard phase == .ready, !requestingAccess, needsFullDiskAccess else { return false }
        redetect()
        await task?.value
        guard !Task.isCancelled, phase == .ready else { return false }
        return profiles.contains { profile in
            profile.browser == .safari && !profile.needsFullDiskAccess &&
                (profile.availability(of: .bookmarks).isImportable || profile.availability(of: .history).isImportable)
        }
    }

    /// The window ended while browsers were still being looked for: stop
    /// the scan so it neither keeps probing nor updates a closed step. A
    /// running import is left alone (it finishes after the window moves on).
    public func stopDetecting() {
        guard phase == .detecting else { return }
        task?.cancel()
        task = nil
        phase = .idle
    }

    public func redetect() {
        // Never under a running import: its rows and summary would be lost.
        guard !isImporting else { return }
        endAuthorization()
        accessRequest += 1
        requestingAccess = false
        accessNotGranted = false
        task?.cancel()
        phase = .detecting
        let browserFilter = self.browserFilter
        task = Task { [weak self, services] in
            // A cancelled scan (stopDetecting, a newer redetect) stops before its next probe.
            let found = await services.detectBrowsers().filter { browserFilter?($0.browser, $0.appURL) ?? true }
            guard !Task.isCancelled else { return }
            let awaiting = await services.browsersAwaitingAccess().filter { browserFilter?($0, nil) ?? true }
            guard !Task.isCancelled else { return }
            let chromiumPasswords = found.contains { $0.profiles.contains { $0.availability(of: .passwords).isImportable } }
            let store = chromiumPasswords ? await services.canImportPasswords() : false
            guard !Task.isCancelled else { return }
            let choices = await services.importTargets()
            guard !Task.isCancelled else { return }
            let earlier = await services.earlierImportTargets()
            guard let self, !Task.isCancelled else { return }
            let previousProfileIDs = Set(profiles.map(\.id))
            sources = Self.edgeFirst(found)
            let profileIDs = Set(profiles.map(\.id))
            let newProfileIDs = profileIDs.subtracting(previousProfileIDs)
            targetChoices = choices
            let destinationIDs = Set(choices.map(\.id))
            // Use saved destinations for new rows. An existing row's missing target means New Profile.
            // Built aside and written once, only on a change: a rescan that moves nothing wakes no view.
            let keptTargets = targets
                .merging(earlier.filter { newProfileIDs.contains($0.key) }) { current, _ in current }
                .filter { profileIDs.contains($0.key) && destinationIDs.contains($0.value) }
            if keptTargets != targets { targets = keptTargets }
            awaitingAccess = awaiting
            // Checked like the rest the first time it is offered; Import asks before anything is read.
            if store, !passwordStore, presetKinds?.contains(.passwords) ?? true { kinds.insert(.passwords) }
            if !store { kinds.remove(.passwords) }
            passwordStore = store
            // A folder grant or rescan can discover new profiles without changing existing selections.
            let keptSelection = selectedProfiles.intersection(profileIDs).union(newProfileIDs)
            if keptSelection != selectedProfiles { selectedProfiles = keptSelection }
            phase = .ready
        }
    }

    /// Edge leads, stable before its channels (the browser people most
    /// often come from on a work Mac); the rest keep detection order.
    nonisolated static func edgeFirst(_ sources: [BrowserSource]) -> [BrowserSource] {
        let edge: [ImportBrowser] = [.edge, .edgeBeta, .edgeDev, .edgeCanary]
        let edges = sources.filter { edge.contains($0.browser) }
            .sorted { (edge.firstIndex(of: $0.browser) ?? 0) < (edge.firstIndex(of: $1.browser) ?? 0) }
        return edges + sources.filter { !edge.contains($0.browser) }
    }

    /// Setup shows locked rows as unchecked until the next successful detection.
    var excludeBlockedProfiles = false
    public func isSelected(_ profile: BrowserSourceProfile) -> Bool {
        guard selectedProfiles.contains(profile.id) else { return false }
        guard excludeBlockedProfiles else { return true }
        return !profile.needsFullDiskAccess && !sources.contains { $0.browser == profile.browser && $0.needsFullDiskAccess }
    }

    /// Where `profile`'s row is in the current or last import.
    public func rowState(_ profile: BrowserSourceProfile) -> RowState {
        switch phase {
        case .importing(let progress):
            guard let index = running?.items.firstIndex(where: { $0.profile.id == profile.id }) else { return .idle }
            guard let progress, index <= progress.profileIndex else { return .waiting }
            let counts = rowCounts[profile.id] ?? ImportCounts()
            return index < progress.profileIndex ? .done(counts) : .importing(progress.kind, counts)
        case .finished(let summary):
            guard running?.items.contains(where: { $0.profile.id == profile.id }) == true else { return .idle }
            if let failure = summary.failures[profile.id] { return .failed(failure) }
            // The summary's own batch is exact; progress reports can arrive late or out of order.
            let batch = summary.batches.first { $0.source.browser == profile.browser && $0.source.profileDirectory == profile.directoryName }
            return .done(batch?.counts ?? rowCounts[profile.id] ?? ImportCounts())
        default:
            return .idle
        }
    }

    /// Everything that came over, once the import finished.
    public var summary: ImportSummary? {
        if case .finished(let summary) = phase { summary } else { nil }
    }

    public func toggle(_ profile: BrowserSourceProfile) {
        guard canEditSelection, profiles.contains(profile) else { return }
        if selectedProfiles.remove(profile.id) == nil { selectedProfiles.insert(profile.id) }
    }

    /// Checks only `preset` (the cookie import card opens the step on
    /// cookies); the person can still check the other kinds. Ignored while
    /// an import or its consent screen runs; a finished import may be followed by another.
    public func preset(kinds preset: Set<ImportDataKind>, into target: String? = nil) {
        guard !isImporting, !isConfirmingPasswords else { return }
        presetKinds = preset
        kinds = preset.filter { $0 != .passwords || passwordStore }
        mergeTarget = target
    }

    public func toggleKeepInSync() {
        guard canEditSelection else { return }
        keepsHistoryInSync.toggle()
    }

    /// The cmux profile a row goes into: nil is the source's own matching profile.
    public func target(_ profile: BrowserSourceProfile) -> String? { mergeTarget ?? targets[profile.id] }

    /// Picks the cmux profile `profile` goes into; nil makes its own.
    public func setTarget(_ target: String?, for profile: BrowserSourceProfile) {
        guard canEditSelection, mergeTarget == nil, profiles.contains(profile) else { return }
        guard let target, targetChoices.contains(where: { $0.id == target }) else {
            targets[profile.id] = nil
            return
        }
        targets[profile.id] = target
    }

    /// Back to one new profile per source (the step opened from anywhere but the card).
    public func resetTarget() {
        guard !isImporting, !isConfirmingPasswords else { return }
        mergeTarget = nil
    }

    /// Import from Another Browser…: the exported files, into this step's target profile.
    public func importFromFiles() { services.importFromFiles(into: mergeTarget) }

    public func toggle(_ kind: ImportDataKind) {
        guard canEditSelection, kindChoices.contains(kind) else { return }
        if kinds.remove(kind) == nil { kinds.insert(kind) }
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

    /// Touch ID (or the Mac's password) is up, before any Keychain read.
    public private(set) var authorizing = false
    /// The last confirmation did not complete; nothing was read.
    public private(set) var authorizationDenied = false
    /// Which Touch ID request may still start the import: Back, Import
    /// Without Passwords, Cancel and a new request each move it on, so a late
    /// answer to an earlier sheet never imports.
    @ObservationIgnored private var authorizationRequest = 0

    public var isImporting: Bool {
        if case .importing = phase { return true }
        return false
    }

    /// Starts the import of the checked profiles; does nothing when none is
    /// checked. With passwords to bring, the first call only shows the
    /// consent screen (every profile agreed to). From there the next one is
    /// the single confirmation: Touch ID or the Mac's password first, then
    /// the import, whose Keychain reads macOS asks about once per browser.
    public func start() {
        guard canStart else { return }
        if canEditSelection, !passwordProfiles.isEmpty {
            passwordConsent = Set(passwordProfiles.map(\.id))
            authorizationDenied = false
            phase = .confirmingPasswords
            startedAt = .now
            return
        }
        if isConfirmingPasswords, !passwordConsent.isEmpty {
            authorizing = true
            authorizationDenied = false
            authorizationRequest += 1
            let request = authorizationRequest
            task = Task { [weak self, services] in
                let allowed = await services.authorizePasswordRead(reason: OnboardingStrings.passwordsAuthReason)
                // Back, Import Without Passwords or Cancel while the sheet was up: that choice stands.
                guard let self, self.authorizationRequest == request else { return }
                self.authorizing = false
                guard !Task.isCancelled, self.isConfirmingPasswords else { return }
                if allowed { self.beginImport() } else { self.authorizationDenied = true }
            }
            return
        }
        beginImport()
    }

    private func beginImport() {
        guard !plan.items.isEmpty else {
            phase = .ready
            return
        }
        let plan = plan
        running = plan; bases = [:]; rowCounts = [:]
        importRunID += 1; let runID = importRunID
        phase = .importing(nil)
        startedAt = .now
        task = Task { [weak self, services] in
            do {
                let summary = try await services.runImport(plan) { progress in
                    guard let self, self.importRunID == runID, case .importing = self.phase else { return }
                    self.record(progress)
                    self.phase = .importing(progress)
                }
                if let self, self.importRunID == runID { self.phase = .finished(summary) }
            } catch is CancellationError {
                if let self, self.importRunID == runID { self.phase = .cancelled }
            } catch {
                if let self, self.importRunID == runID { self.phase = .failed(error.localizedDescription) }
            }
        }
    }

    /// On the consent screen: agree or not for one profile.
    public func toggleConsent(_ profile: BrowserSourceProfile) {
        guard isConfirmingPasswords, !authorizing, passwordProfiles.contains(profile) else { return }
        if passwordConsent.remove(profile.id) == nil { passwordConsent.insert(profile.id) }
    }

    /// On the consent screen: import everything else, no passwords.
    public func skipPasswords() {
        guard isConfirmingPasswords else { return }
        endAuthorization()
        passwordConsent = []
        beginImport()
    }

    /// Leaves the consent screen for the list, nothing read.
    public func backFromConsent() {
        guard isConfirmingPasswords else { return }
        endAuthorization()
        passwordConsent = []
        phase = .ready
    }

    /// Drops a pending Touch ID answer: whatever it says, it starts nothing.
    private func endAuthorization() {
        authorizationRequest += 1
        authorizing = false
        authorizationDenied = false
    }

    private func record(_ progress: ImportProgress) {
        guard progress.profileIndex < progress.profileCount else { return }
        let id = progress.profile.id
        let base = bases[id] ?? progress.counts
        bases[id] = base
        rowCounts[id] = progress.counts - base
    }

    public func cancel() {
        importRunID += 1; endAuthorization()
        if explainingAccess != nil { cancelAccess() }
        if requestingAccess {
            accessRequest += 1
            requestingAccess = false
        }
        guard let task else { return }
        task.cancel()
        self.task = nil
        if case .importing = phase { phase = .cancelled }
        if phase == .detecting { phase = .idle }
    }

    public func openFullDiskAccessSettings() {
        services.openExternal(.systemSettingsFullDiskAccess)
    }
}
