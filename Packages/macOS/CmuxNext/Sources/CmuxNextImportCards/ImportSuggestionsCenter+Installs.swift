import AppKit
import CmuxNextBrowserImport
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextImportSuggestions
import Foundation
import os

/// Another cmux install's settings and setup (a DEV build, NIGHTLY, RC, the release), through the
/// bundled `cmux import`: the Rust `cmux-install-import` crate finds the installs, plans the dry run
/// and applies it (a backup of every file first). This side only runs the command and draws its
/// answers: Settings › Import's rows (one per install, its dry run's counts, Import and Replace
/// Differing…) and the first launch's one-time offer.
extension ImportSuggestionsCenter {
    /// Reads the other installs and their dry runs (`cmux import --json`, then `cmux import --from KEY
    /// --json` for each) when none was read in the last ``rescanInterval``. Settings › Import's list
    /// calls it, so the launch and activation scan never starts the CLI.
    func readInstallsIfStale() {
        guard installRead == nil else { return }
        guard let host else { installsWanted = true; return }
        installsWanted = false
        if let at = installsReadAt, now().timeIntervalSince(at) < Self.rescanInterval { return }
        let cli = host.cli, startedAt = now()
        // task-owner: ImportSuggestionsCenter.installRead (one read at a time; it ends with its last dry run)
        installRead = Task { [weak self] in
            var found: [ImportFinding]?
            if let url = await cli() { found = await Self.readInstalls(at: url) }
            guard let self else { return }
            installRead = nil
            // A read whose `cmux` did not resolve or run is not fresh: the next listing asks again.
            guard let found else { return }
            installsReadAt = startedAt
            installs = found
            icons.load(found.compactMap(\.bundleID))
        }
    }

    /// Runs card `id`'s install import (`cmux import --from KEY --apply`, with `--replace --yes` for a
    /// Replace Differing… job). Without `--replace` every value this build has with another value is
    /// kept. `announce`: the first launch's offer started it, so its end says so in a toast.
    func runInstall(_ id: String, announce: Bool = false) {
        guard running[id] == nil, let host, let key = ImportFinding.installKey(id), let job = ledger.job(id) else { return }
        let replace = job.replace == true
        let name = job.sourceName ?? key
        let cli = host.cli
        running[id] = Task { [weak self] in
            var applied = false
            if let url = await cli() { applied = await Self.apply(at: url, from: key, replace: replace) }
            guard let self else { return }
            ledger.update(id) { job in
                if applied { job.finishedStep(0, counts: ImportCounts(), now: now()) } else { job.failed(.importFailed, now: now()) }
            }
            saveLedger()
            running[id] = nil
            if announce { Self.toast(applied ? ImportSuggestionStrings.offerDone(name) : ImportSuggestionStrings.offerFailed(name)) }
            // What is left to bring (or to replace), now that this run is in.
            installsReadAt = nil
            readInstallsIfStale()
        }
    }

    /// Replace Differing…: asks the person natively first, whoever pressed it, then imports taking the
    /// other install's values where they differ. One question at a time.
    func askReplace(_ id: String) throws {
        guard let finding = everything.first(where: { $0.id == id }), finding.kind == .cmuxInstall,
              let key = ImportFinding.installKey(id) else { throw ImportCardsFailure.noSuchCard(id) }
        guard !asking, ledger.job(id)?.isActive != true else { return }
        asking = true
        let replace = CmuxDialogButton(id: "replace", title: ImportSuggestionStrings.replaceConfirm, role: .destructive)
        let spec = CmuxDialogSpec(usesTransientMaterial: true, title: ImportSuggestionStrings.replaceTitle(finding.name),
                                  lines: [ImportSuggestionStrings.replaceDetail(finding.name), ImportSuggestionStrings.replaceBackup],
                                  buttons: [.cancel(), replace], identifier: "cmux.dialog.importReplace")
        let window = NSApp.keyWindow ?? NSApp.mainWindow
        CmuxDialogCenter.shared.present(spec, in: window.map { .window($0) } ?? .app) { [weak self] answer in
            guard let self else { return }
            asking = false
            guard answer.button == "replace", ledger.job(id)?.isActive != true else { return }
            put(ImportJob(install: key, name: finding.name, replace: true, now: now()))
            runInstall(id)
        }
    }

    // MARK: First launch

    /// The first launch's one-time offer: when `cmux import offer` says to offer (the person has not
    /// answered and another install, or Ghostty's config, has something this build lacks), one dialog
    /// names the best source. Import runs `--apply` without `--replace` (nothing this build has is
    /// overwritten); Not Now records the answer (`offer --answered`). A dialog nobody answered (the
    /// app quit) records nothing, so the next launch asks again.
    ///
    /// `byDefault`: the classic migration's launch gate (shipping builds yes; dev builds and test hosts only
    /// with `CMUX_NEXT_CLASSIC_MIGRATION=1`, or a test seam). `CMUX_NEXT_INSTALL_IMPORT_OFFER=1` or `=0` overrides it.
    public func offerInstallImportAtLaunch(byDefault: Bool) async {
        let on = switch ProcessInfo.processInfo.environment["CMUX_NEXT_INSTALL_IMPORT_OFFER"] {
        case "1": true
        case "0": false
        default: byDefault
        }
        guard on, !offering, let host,
              let cli = await host.cli(), let offer = await Self.readOffer(at: cli), offer.offer else { return }
        let source = offer.sources.first
        guard source != nil || offer.ghostty else { return }
        let name = source?.name ?? "Ghostty"
        offering = true
        defer { offering = false }
        let window = NSApp.keyWindow ?? NSApp.mainWindow
        let answer = await CmuxDialogCenter.shared.present(Self.offerSpec(name: name, ghostty: source == nil),
                                                           in: window.map { .window($0) } ?? .app)
        guard !answer.isDismissal else { return }
        guard answer.button == Self.offerImportButton else {
            _ = await Self.importCLI(cli, ["import", "offer", "--answered", "--json"])
            return
        }
        if let source {
            // The same job as the row's Import, so Settings › Import shows how it went; `--apply` records the answer.
            let id = ImportFinding.installID(source.key)
            guard ledger.job(id)?.isActive != true else { return }
            put(ImportJob(install: source.key, name: source.name, replace: false, now: now()))
            runInstall(id, announce: true)
        } else {
            let applied = await Self.apply(at: cli, from: "ghostty", replace: false)
            // Ghostty's apply records no answer of its own.
            _ = await Self.importCLI(cli, ["import", "offer", "--answered", "--json"])
            Self.toast(applied ? ImportSuggestionStrings.offerDone(name) : ImportSuggestionStrings.offerFailed(name))
        }
    }

    static let offerImportButton = "import"

    /// The offer's dialog: the classic prompt's card (``ClassicImportPreview/dialogSpec()``), naming the source.
    static func offerSpec(name: String, ghostty: Bool) -> CmuxDialogSpec {
        CmuxDialogSpec(usesTransientMaterial: false, title: ImportSuggestionStrings.offerTitle(name),
                       lines: [ghostty ? ImportSuggestionStrings.offerGhostty : ImportSuggestionStrings.install(name), ImportSuggestionStrings.offerLater],
                       buttons: [.cancel(ImportSuggestionStrings.notNow),
                                 CmuxDialogButton(id: offerImportButton, title: ImportSuggestionStrings.importButton, role: .default)],
                       leadsWithIcon: false, identifier: "cmux.dialog.installImport", usesNeutralSheetStyle: true)
    }

    static func toast(_ message: String) {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        _ = CmuxToastCenter.shared.show(CmuxToast(id: "installImport", message: message), in: window)
    }

    // MARK: The CLI

    /// `cmux <arguments>` off the main thread: its stdout (a failed run prints its JSON there too), nil
    /// when it did not run.
    @concurrent nonisolated static func importCLI(_ cli: URL, _ arguments: [String], timeout: Duration = .seconds(60)) async -> Data? {
        do {
            return try await ProcessRunner.run(executable: cli, arguments: arguments, environment: ProcessInfo.processInfo.environment,
                                               timeout: timeout, clock: ContinuousClock()).stdout
        } catch {
            Logger(subsystem: "com.cmuxterm.app.next", category: "import")
                .error("cmux \(arguments.first ?? "", privacy: .public) did not run: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// The other installs with something to bring or to replace, each with its dry run's counts.
    /// nil when `cmux import --json` did not run or answer.
    @concurrent nonisolated static func readInstalls(at cli: URL) async -> [ImportFinding]? {
        guard let list = await importCLI(cli, ["import", "--json"]).flatMap({ decodeReply(InstallList.self, $0) })
        else { return nil }
        var found: [ImportFinding] = []
        for install in list.installs where install.this != true {
            guard let reply = await importCLI(cli, ["import", "--from", install.key, "--json"])
                .flatMap({ decodeReply(InstallDryRun.self, $0) }) else { continue }
            let summary = reply.plan.summary
            let counts = InstallImportCounts(key: install.key, add: summary.map(\.add).reduce(0, +),
                                             differs: summary.map(\.differs).reduce(0, +), steps: summary.map(\.steps).reduce(0, +))
            // Nothing to add and nothing that differs: no row (everything there is here already).
            guard counts.adds || counts.differs > 0 else { continue }
            found.append(ImportFinding(id: ImportFinding.installID(install.key), kind: .cmuxInstall, name: install.name,
                                       count: nil, install: counts, bundleID: install.bundleId))
        }
        return found
    }

    @concurrent nonisolated static func readOffer(at cli: URL) async -> InstallOffer? {
        await importCLI(cli, ["import", "offer", "--json"]).flatMap { decodeReply(InstallOffer.self, $0) }
    }

    /// `cmux import --from SOURCE --apply [--replace --yes]`: whether it applied with nothing failed.
    @concurrent nonisolated static func apply(at cli: URL, from source: String, replace: Bool) async -> Bool {
        let arguments = ["import", "--from", source, "--apply", "--json"] + (replace ? ["--replace", "--yes"] : [])
        // Workspaces and browser profiles are made through the app, one by one: a large import takes a while.
        guard let reply = await importCLI(cli, arguments, timeout: .seconds(900))
            .flatMap({ decodeReply(InstallApplied.self, $0) }) else { return false }
        return reply.applied && (reply.failed ?? []).isEmpty
    }
}

/// `cmux import --json`'s answers, only the members the cards read (cmux-tui `cli/install_import.rs`).
extension ImportSuggestionsCenter {
    nonisolated struct InstallList: Decodable {
        nonisolated struct Install: Decodable {
            var key: String
            var name: String
            var bundleId: String?
            var this: Bool?
        }
        var installs: [Install]
    }

    nonisolated struct InstallCount: Decodable {
        var add: Int
        var differs: Int
        var steps: Int
    }

    nonisolated struct InstallDryRun: Decodable {
        nonisolated struct Plan: Decodable { var summary: [InstallCount] }
        var plan: Plan
    }

    nonisolated struct InstallOffer: Decodable {
        nonisolated struct Source: Decodable {
            var key: String
            var name: String
        }
        var offer: Bool
        var sources: [Source]
        var ghostty: Bool
    }

    nonisolated struct InstallApplied: Decodable {
        nonisolated struct Failure: Decodable { var item: String? }
        var applied: Bool
        var failed: [Failure]?
    }

    nonisolated static func decodeReply<T: Decodable>(_ type: T.Type, _ data: Data) -> T? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try? decoder.decode(type, from: data)
    }
}
