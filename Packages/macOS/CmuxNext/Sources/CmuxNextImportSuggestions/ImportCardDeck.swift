public import CmuxNextBrowserImport
public import Foundation

/// The cards Settings › Import lists, from what the scan found, what the person
/// dismissed, the Chief's requests and the jobs: everything found, dismissed ones
/// too. Pure, so every rule here is a unit test. Home and New Tab show no cards.
public nonisolated struct ImportCardDeck: Sendable {
    public var findings: [ImportFinding]
    public var state: ImportSuggestionState
    public var jobs: ImportJobLedger
    /// The source apps' bundle ids, for icons (the browser registry's first id).
    public var apps: [String: String]

    public init(findings: [ImportFinding], state: ImportSuggestionState, jobs: ImportJobLedger, apps: [String: String] = [:]) {
        self.findings = findings
        self.state = state
        self.jobs = jobs
        self.apps = apps
    }

    public func list() -> ImportCardList {
        ImportCardList(title: ImportSuggestionStrings.settingsTitle, cards: cards())
    }

    public func cards() -> [ImportCard] {
        var cards: [ImportCard] = []
        var placed = Set<String>()
        // The Chief's requests lead: they answer something the person just ran into.
        for request in state.requests where jobs.job(request.id) == nil {
            cards.append(card(for: request))
            placed.insert(request.id)
        }
        // Jobs: running and paused first, then failed, then finished.
        let order: [ImportJob.Phase: Int] = [.running: 0, .paused: 1, .failed: 2, .done: 3]
        for job in jobs.jobs.sorted(by: { (order[$0.phase] ?? 9, $1.updatedAt) < (order[$1.phase] ?? 9, $0.updatedAt) }) {
            guard !placed.contains(job.id) else { continue }
            placed.insert(job.id)
            cards.append(card(for: job, finding: findings.first { $0.id == job.id }))
        }
        for finding in findings where !placed.contains(finding.id) {
            cards.append(card(for: finding, dismissed: state.hides(finding)))
        }
        return cards
    }

    // MARK: Cards

    func app(_ finding: ImportFinding) -> String? {
        if let browser = finding.browser { return apps[finding.id] ?? browser.bundleIDs.first }
        return apps[finding.id] ?? finding.bundleID
    }

    func facts(_ finding: ImportFinding) -> String {
        switch finding.kind {
        case .browser:
            if finding.access == .needsFullDiskAccess { return ImportSuggestionStrings.needsFullDiskAccess }
            let kinds = ImportSuggestionStrings.list(finding.kinds.map(ImportSuggestionStrings.kind))
            // Safari has one store, no profiles to count.
            guard finding.browser?.family != .safari else { return kinds }
            return "\(ImportSuggestionStrings.profiles(finding.profiles.count)) · \(kinds)"
        case .claudeCode: return ImportSuggestionStrings.sessions(finding.count ?? 0)
        case .codex: return ImportSuggestionStrings.threads(finding.count ?? 0)
        case .cmuxClassic:
            guard let count = finding.count else { return "" }
            return finding.offersNothingNew ? ImportSuggestionStrings.classicAllHere : ImportSuggestionStrings.workspaces(count)
        case .conductor: return ImportSuggestionStrings.workspaces(finding.count ?? 0)
        case .iterm2: return ImportSuggestionStrings.profiles(finding.count ?? 0)
        case .ghostty: return ImportSuggestionStrings.inUse
        case .cmuxInstall:
            guard let counts = finding.install else { return "" }
            var parts: [String] = []
            if counts.add + counts.steps > 0 { parts.append(ImportSuggestionStrings.installNew(counts.add + counts.steps)) }
            if counts.differs > 0 { parts.append(ImportSuggestionStrings.installDiffer(counts.differs)) }
            return parts.joined(separator: " · ")
        }
    }

    func benefit(_ finding: ImportFinding) -> String {
        switch finding.kind {
        case .browser:
            if finding.access == .needsFullDiskAccess { return ImportSuggestionStrings.safariAccess }
            return finding.kinds.contains(.cookies) ? ImportSuggestionStrings.browserSignedIn(finding.name)
                : ImportSuggestionStrings.browserHistory(finding.name)
        case .claudeCode: return ImportSuggestionStrings.claudeCode
        case .codex: return ImportSuggestionStrings.codex
        case .cmuxClassic: return finding.offersNothingNew ? ImportSuggestionStrings.classicAgain : ImportSuggestionStrings.classic
        case .conductor: return ImportSuggestionStrings.conductor
        case .iterm2: return ImportSuggestionStrings.iterm2
        case .ghostty: return ImportSuggestionStrings.ghostty
        case .cmuxInstall: return ImportSuggestionStrings.install(finding.name)
        }
    }

    /// The button that imports this source.
    static func startButton(_ kind: ImportSourceKind) -> ImportCard.Button {
        switch kind {
        case .browser: .init(.start, ImportSuggestionStrings.importButton)
        case .claudeCode, .codex: .init(.start, ImportSuggestionStrings.showChats)
        case .cmuxClassic, .conductor: .init(.start, ImportSuggestionStrings.importWorkspaces)
        case .iterm2: .init(.start, ImportSuggestionStrings.importColors)
        case .ghostty: .init(.open, ImportSuggestionStrings.openConfig)
        case .cmuxInstall: .init(.start, ImportSuggestionStrings.importButton)
        }
    }

    func card(for finding: ImportFinding, dismissed: Bool) -> ImportCard {
        var primary: ImportCard.Button? = finding.offersNothingNew ? .init(.start, ImportSuggestionStrings.importAgain) : Self.startButton(finding.kind)
        var secondary: [ImportCard.Button] = []
        var state = ImportCard.State.ready
        if finding.access == .needsFullDiskAccess {
            primary = .init(.open, ImportSuggestionStrings.openSystemSettings)
            state = .info
        } else if finding.access == .inUse {
            state = .info
        }
        if finding.kind == .browser, finding.access == .ready { secondary.append(.init(.more, ImportSuggestionStrings.more)) }
        // Another cmux install: Import only adds (nothing to add, no Import); Replace Differing… is its own,
        // confirmed step (`ImportSuggestionsCenter.askReplace`).
        if let counts = finding.install {
            if !counts.adds { primary = nil }
            if counts.differs > 0 { secondary.append(.init(.replace, ImportSuggestionStrings.replaceButton)) }
        }
        if dismissed {
            secondary.append(.init(.restore, ImportSuggestionStrings.showAgain))
        } else if finding.access != .inUse {
            secondary.append(.init(.dismiss, ImportSuggestionStrings.notNow))
        }
        return ImportCard(id: finding.id, kind: finding.kind, app: app(finding), title: finding.name, facts: facts(finding),
                          benefit: benefit(finding), state: state, primary: primary, secondary: secondary, dismissed: dismissed)
    }

    func card(for request: ImportRequest) -> ImportCard {
        ImportCard(id: request.id, kind: .browser, app: apps["browser.\(request.browser.rawValue)"] ?? request.browser.bundleIDs.first,
                   title: ImportSuggestionStrings.requestTitle(browser: request.browser.displayName, site: request.site),
                   facts: ImportSuggestionStrings.requestedBy(ImportSuggestionStrings.chief),
                   benefit: ImportSuggestionStrings.request(site: request.site), reason: request.reason.isEmpty ? nil : request.reason,
                   requestedBy: ImportSuggestionStrings.chief, state: .ready,
                   primary: .init(.start, ImportSuggestionStrings.importButton), secondary: [.init(.dismiss, ImportSuggestionStrings.notNow)])
    }

    func card(for job: ImportJob, finding: ImportFinding?) -> ImportCard {
        let name = finding?.name ?? job.sourceName ?? job.browser?.displayName ?? job.kind.displayName
        let title = job.site.map { ImportSuggestionStrings.requestTitle(browser: name, site: $0) } ?? name
        let factsText = finding.map { self.facts($0) } ?? ""
        let benefitText = job.site.map { ImportSuggestionStrings.request(site: $0) } ?? finding.map { self.benefit($0) } ?? ""
        var card = ImportCard(id: job.id, kind: job.kind, app: job.browser?.bundleIDs.first ?? finding.flatMap { self.app($0) }, title: title,
                              facts: factsText, benefit: benefitText, state: .running, progress: job.fraction, primary: nil, secondary: [])
        switch job.phase {
        case .running:
            card.status = ImportSuggestionStrings.running
        case .paused:
            card.state = .paused
            card.status = job.pause == .needsPerson ? ImportSuggestionStrings.needsPerson : ImportSuggestionStrings.interrupted
            card.primary = .init(.resume, ImportSuggestionStrings.resume)
            card.secondary = [.init(.hide, ImportSuggestionStrings.notNow)]
        case .failed:
            card.state = .failed
            card.progress = nil
            card.status = switch job.failure {
            case .declined: ImportSuggestionStrings.declined
            case .sourceGone: ImportSuggestionStrings.sourceGone
            case .importFailed, nil: ImportSuggestionStrings.failed
            }
            // retry-prompt-ok: running it again reads another app's data (and may ask for Full Disk Access or a
            // keychain password), and a declined or gone source needs the person first (ImportCardAction.startsWork).
            card.primary = .init(.retry, ImportSuggestionStrings.retry)
            card.secondary = [.init(.hide, ImportSuggestionStrings.notNow)]
        case .done:
            card.state = .done
            card.progress = nil
            card.status = Self.doneStatus(job)
            switch job.kind {
            case .claudeCode, .codex: card.primary = .init(.open, ImportSuggestionStrings.showChats)
            case .iterm2: card.primary = .init(.open, ImportSuggestionStrings.openAppearance)
            // Settings › Import runs it again while Classic has a saved session; the ledger brings nothing twice.
            case .cmuxClassic: card.primary = finding != nil ? .init(.start, ImportSuggestionStrings.importAgain) : nil
            // Again while Conductor's data is here; its ledger adopts nothing twice.
            case .conductor: card.primary = finding != nil ? .init(.start, ImportSuggestionStrings.importAgain) : nil
            case .browser, .ghostty, .cmuxInstall: card.primary = nil
            }
            card.secondary = [.init(.hide, ImportSuggestionStrings.done)]
            // An import that kept this build's differing values offers Replace Differing… after it.
            if job.kind == .cmuxInstall, job.replace != true, (finding?.install?.differs ?? 0) > 0 {
                card.secondary.insert(.init(.replace, ImportSuggestionStrings.replaceButton), at: 0)
            }
        }
        return card
    }

    static func doneStatus(_ job: ImportJob) -> String {
        switch job.kind {
        case .claudeCode, .codex: return ImportSuggestionStrings.doneChats
        case .iterm2: return ImportSuggestionStrings.doneTheme
        case .cmuxClassic:
            // An accepted settings import can succeed without opening a workspace.
            if job.opened == 0 { return ImportSuggestionStrings.done }
            return job.opened.map(ImportSuggestionStrings.importedSessions) ?? ImportSuggestionStrings.doneClassic
        case .conductor: return ImportSuggestionStrings.doneConductor
        case .ghostty: return ImportSuggestionStrings.doneNothing
        case .cmuxInstall: return job.replace == true ? ImportSuggestionStrings.doneInstallReplaced : ImportSuggestionStrings.doneInstall
        case .browser:
            var parts: [String] = []
            if job.counts.history > 0 { parts.append(ImportSuggestionStrings.pages(job.counts.history)) }
            if job.counts.bookmarks > 0 { parts.append(ImportSuggestionStrings.bookmarks(job.counts.bookmarks)) }
            if job.counts.cookies > 0 { parts.append(ImportSuggestionStrings.cookies(job.counts.cookies)) }
            return parts.isEmpty ? ImportSuggestionStrings.doneNothing : ImportSuggestionStrings.done(ImportSuggestionStrings.list(parts))
        }
    }
}

extension ImportSourceKind {
    /// The source's name when no scan names it (a job whose source went away).
    nonisolated var displayName: String {
        switch self {
        case .browser: ""
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .ghostty: "Ghostty"
        case .iterm2: "iTerm2"
        case .cmuxClassic: "cmux Classic"
        case .conductor: "Conductor"
        case .cmuxInstall: "cmux"
        }
    }
}
