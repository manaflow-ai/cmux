import CmuxNextCompat
import CmuxNextBrowserImport
@testable import CmuxNextImportSuggestions
import Foundation
import Testing

/// The cards Settings › Import lists, dismissals that stick until something new
/// appears, the Chief's requests, and jobs that survive a relaunch.
struct ImportCardDeckTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static let chrome = ImportFinding(id: "browser.chrome", kind: .browser, browser: .chrome, name: "Chrome",
                                      profiles: [.init(directoryName: "Default", kinds: [.history, .bookmarks, .cookies]),
                                                 .init(directoryName: "Profile 1", kinds: [.history, .passwords])])
    static let claude = ImportFinding(id: "agents.claudeCode", kind: .claudeCode, name: "Claude Code", count: 412)
    static let safari = ImportFinding(id: "browser.safari", kind: .browser, browser: .safari, name: "Safari",
                                      profiles: [.init(directoryName: "Safari", kinds: [.history])], access: .needsFullDiskAccess)
    static let ghostty = ImportFinding(id: "terminal.ghostty", kind: .ghostty, name: "Ghostty", access: .inUse)
    /// cmux Classic with a saved session whose workspaces all came over already.
    static let classicAllHere = ImportFinding(id: "cmux.classic", kind: .cmuxClassic, name: "cmux Classic", count: 0)

    static func deck(_ findings: [ImportFinding], state: ImportSuggestionState = ImportSuggestionState(),
                     jobs: ImportJobLedger = ImportJobLedger()) -> ImportCardDeck {
        ImportCardDeck(findings: findings, state: state, jobs: jobs)
    }

    @Test func settingsListsEverythingFound() {
        let cards = Self.deck([Self.chrome, Self.safari, Self.ghostty]).cards()
        #expect(cards.map(\.id) == ["browser.chrome", "browser.safari", "terminal.ghostty"])
        #expect(cards[0].primary?.action == .start)
        #expect(cards[0].secondary.map(\.action) == [.more, .dismiss])
        #expect(!cards[0].facts.isEmpty && !cards[0].benefit.isEmpty)
        #expect(cards[1].state == .info && cards[1].primary?.action == .open)
        #expect(cards[2].state == .info && cards[2].secondary.isEmpty)
    }

    @Test func aDismissedCardStaysGoneUntilSomethingNewAppears() {
        var state = ImportSuggestionState()
        state.dismiss(Self.chrome)
        state.dismiss(Self.claude)
        let dismissed = { (findings: [ImportFinding]) in Self.deck(findings, state: state).cards().filter(\.dismissed).map(\.id) }
        #expect(dismissed([Self.chrome, Self.claude]) == ["browser.chrome", "agents.claudeCode"])
        // More sessions is ordinary use: still dismissed.
        var grown = Self.claude
        grown.count = 900
        // A new Chrome profile is something new: back.
        var newProfile = Self.chrome
        newProfile.profiles.append(.init(directoryName: "Profile 2", kinds: [.history]))
        #expect(dismissed([newProfile, grown]) == ["agents.claudeCode"])
        // A profile imported elsewhere (Chrome holds less now) is not new: still dismissed.
        var fewer = Self.chrome
        fewer.profiles = Array(fewer.profiles.prefix(1))
        fewer.profiles[0].kinds = Array(fewer.profiles[0].kinds.prefix(1))
        #expect(dismissed([fewer]) == ["browser.chrome"])
        // A dismissed card stays listed, with Show Again.
        let settings = Self.deck([Self.claude], state: state).cards()
        #expect(settings.first?.dismissed == true)
        #expect(settings.first?.secondary.map(\.action) == [.restore])
    }

    @Test func aChiefRequestLeadsAndNamesItsSite() throws {
        var state = ImportSuggestionState()
        let site = try #require(ImportRequest.site("https://GitHub.com/login"))
        state.raise(ImportRequest(browser: .chrome, site: site, reason: "The page asks to sign in.", requestedAt: Self.now))
        let cards = Self.deck([Self.chrome], state: state).cards()
        #expect(cards.map(\.id) == ["request.cookies.chrome.github.com", "browser.chrome"])
        #expect(cards[0].reason == "The page asks to sign in.")
        #expect(cards[0].title.contains("github.com"))
    }

    @Test(arguments: ["", "localhost", "github.com/../x", "a b.com", "-x.com", "x..com", "x.com."])
    func aRequestNamesOnlyAHost(_ text: String) {
        #expect(ImportRequest.site(text) == nil)
    }

    /// The import keeps every cookie of the site and its subdomains, so a public suffix would bring
    /// every site under it: `co.uk` is every UK company's sign-in, `github.io` every Pages site's.
    @Test(arguments: ["co.uk", "CO.UK", ".com.au", "https://ne.jp/login", "gov.br", "github.io", "vercel.app", "10.0.0.1", "192.168.1.20"])
    func aRequestNeverNamesAPublicSuffix(_ text: String) {
        #expect(ImportRequest.site(text) == nil)
    }

    @Test(arguments: [("bbc.co.uk", "bbc.co.uk"), ("https://Someone.GitHub.io/x", "someone.github.io"), ("go.dev", "go.dev"),
                      ("accounts.google.com", "accounts.google.com"), ("linear.app", "linear.app")])
    func aSiteUnderAPublicSuffixIsOneSite(_ text: String, _ site: String) {
        #expect(ImportRequest.site(text) == site)
    }

    /// A page's Import asks natively first only where the start reads another app's data.
    @Test func onlyAStartThatReadsAnotherAppAsksFirst() {
        #expect(Set(ImportSourceKind.allCases.filter(\.startReadsAnotherApp)) == [.browser, .iterm2, .cmuxInstall])
        #expect(ImportSuggestionStrings.confirmTitle("Chrome").contains("Chrome"))
        #expect(ImportSuggestionStrings.confirmButton(.resume) == ImportSuggestionStrings.resume)
    }

    /// The raiser rides with the request (the consent panel names it); a request saved before that reads as nil.
    @Test func aRequestKeepsWhoRaisedIt() throws {
        let raised = ImportRequest(browser: .chrome, site: "github.com", reason: "", requestedAt: Self.now, raisedBy: "mcp",
                                   agentSession: "session-1", terminal: nil)
        let decoded = try JSONCoders.decodeMillisecondsSince1970(ImportRequest.self, from: JSONEncoder.importJobs.encode(raised))
        #expect(decoded == raised)
        let older = try JSONEncoder.importJobs.encode(ImportRequest(browser: .chrome, site: "github.com", reason: "", requestedAt: Self.now))
        let legacy = try JSONCoders.decodeMillisecondsSince1970(ImportRequest.self, from: older)
        #expect(legacy.raisedBy == nil && legacy.agentSession == nil && legacy.terminal == nil)
    }

    @Test func settingsListsEveryCard() {
        let many = (0..<8).map { ImportFinding(id: "agents.\($0)", kind: .codex, name: "Codex", count: 1) }
        #expect(Self.deck(many).cards().count == 8)
    }

    /// Everything classic saved is already here: Settings › Import keeps the card so the person
    /// can run the import again.
    @Test func settingsKeepsClassicOnceEverythingCameOver() throws {
        let deck = Self.deck([Self.classicAllHere])
        let card = try #require(deck.cards().first)
        #expect(card.id == "cmux.classic" && card.state == .ready)
        #expect(card.primary?.action == .start && card.primary?.title == "Import Again")
        #expect(card.facts != ImportSuggestionStrings.workspaces(0) && !card.facts.isEmpty && !card.benefit.isEmpty)
        // Workspaces still to bring: the one-click card.
        var more = Self.classicAllHere
        more.count = 2
        let first = try #require(Self.deck([more]).cards().first)
        #expect(first.primary?.title == ImportSuggestionStrings.importWorkspaces)
    }

    /// A finished classic import stays offered again in Settings › Import, with what it brought.
    @Test func aFinishedClassicImportOffersItAgainInSettings() throws {
        var job = ImportJob(finding: Self.classicAllHere, now: Self.now)
        job.importedClassic(0, now: Self.now)
        var ledger = ImportJobLedger()
        ledger.put(job)
        let deck = Self.deck([Self.classicAllHere], jobs: ledger)
        let settings = deck.cards().first
        #expect(settings?.state == .done && settings?.primary?.action == .start && settings?.primary?.title == "Import Again")
        #expect(settings?.status == ImportSuggestionStrings.done)
        job.importedClassic(2, now: Self.now)
        ledger.put(job)
        let again = try #require(Self.deck([Self.classicAllHere], jobs: ledger).cards().first)
        #expect(again.state == .done && again.primary?.title == "Import Again" && again.status == ImportSuggestionStrings.importedSessions(2))
        // Classic's saved session is gone: nothing to run again.
        let gone = try #require(Self.deck([], jobs: ledger).cards().first)
        #expect(gone.state == .done && gone.primary == nil)
    }

    @Test func aResumedClassicJobStartsAtZeroProgress() {
        var job = ImportJob(finding: Self.classicAllHere, now: Self.now)
        job.progressed(0.6, now: Self.now)
        job.paused(.interrupted, now: Self.now)
        job.resumed(now: Self.now)
        #expect(job.phase == .running && job.fraction == 0)
        job.progressed(0.4, now: Self.now)
        job.failed(.importFailed, now: Self.now)
        job.resumed(now: Self.now)
        #expect(job.fraction == 0)
    }

    // MARK: Jobs

    @Test func aBrowserJobHasOneStepPerProfileWithoutPasswords() {
        let job = ImportJob(finding: Self.chrome, now: Self.now)
        #expect(job.steps.map(\.profile) == ["Default", "Profile 1"])
        #expect(job.steps.map(\.kinds) == [[.history, .bookmarks, .cookies], [.history]])
        #expect(job.steps.map(\.intoDefault) == [true, false])
    }

    @Test func aRunningJobShowsProgressAndFinishesWithItsCounts() {
        var job = ImportJob(finding: Self.chrome, now: Self.now)
        job.progressed(0.5, now: Self.now)
        #expect(job.fraction == 0.25)
        job.finishedStep(0, counts: ImportCounts(bookmarks: 3, history: 10, cookies: 4), now: Self.now)
        #expect(job.fraction == 0.5 && job.phase == .running)
        job.finishedStep(1, counts: ImportCounts(history: 2), now: Self.now)
        #expect(job.phase == .done && job.counts.history == 12)
        var ledger = ImportJobLedger()
        ledger.put(job)
        let card = Self.deck([], jobs: ledger).cards()
        #expect(card.first?.state == .done && card.first?.secondary.map(\.action) == [.hide])
        // The browser's own Import card does not come back beside its finished job.
        let listed = Self.deck([Self.chrome], jobs: ledger).cards()
        #expect(listed.map(\.id) == ["browser.chrome"] && listed.first?.state == .done)
    }

    @Test func onlyStartResumeAndTryAgainReadAnotherAppsData() {
        #expect(ImportCardAction.allCases.filter(\.startsWork) == [.start, .resume, .retry, .replace])
    }

    @Test func aJobCutOffByAQuitIsPausedAndResumesOnlyWhenNoPromptIsLeft() throws {
        var ledger = ImportJobLedger()
        var chrome = ImportJob(finding: Self.chrome, now: Self.now)
        chrome.finishedStep(1, counts: ImportCounts(), now: Self.now)
        ledger.put(chrome)
        let firefox = ImportFinding(id: "browser.firefox", kind: .browser, browser: .firefox, name: "Firefox",
                                    profiles: [.init(directoryName: "Profiles/a", kinds: [.history, .cookies])])
        ledger.put(ImportJob(finding: firefox, now: Self.now))
        let url = FileManager.default.temporaryDirectory.appending(path: "import-jobs-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try ledger.save(to: url)
        var relaunched = ImportJobLedger.load(from: url)
        relaunched.relaunched(now: Self.now)
        let chromeAfter = try #require(relaunched.job("browser.chrome"))
        #expect(chromeAfter.phase == .paused && chromeAfter.pause == .interrupted)
        #expect(chromeAfter.steps.map(\.done) == [false, true])
        // Chrome's cookies need a Keychain prompt, so it waits for Resume; Firefox's need none.
        #expect(!chromeAfter.resumesQuietly)
        #expect(relaunched.job("browser.firefox")?.resumesQuietly == true)
        let card = try #require(Self.deck([], jobs: relaunched).cards().first { $0.id == "browser.chrome" })
        #expect(card.state == .paused && card.primary?.action == .resume)
    }

    /// A ledger saved by a build that had a source this one dropped (AutoCloud, #76577): that job goes, the paused
    /// Chrome import next to it stays with its progress.
    @Test func aJobOfASourceThisBuildDroppedGoesAndTheOthersStay() throws {
        var ledger = ImportJobLedger()
        var chrome = ImportJob(finding: Self.chrome, now: Self.now)
        chrome.finishedStep(1, counts: ImportCounts(), now: Self.now)
        ledger.put(chrome)
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder.importJobs.encode(ledger)) as? [String: Any])
        var jobs = try #require(json["jobs"] as? [[String: Any]])
        var gone = try #require(jobs.first)
        gone["id"] = "cloud.moveThisMac"
        gone["kind"] = "autoCloud"
        jobs.insert(gone, at: 0)
        json["jobs"] = jobs
        let url = FileManager.default.temporaryDirectory.appending(path: "import-jobs-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        let loaded = ImportJobLedger.load(from: url)
        #expect(loaded.jobs.map(\.id) == ["browser.chrome"], "the ledger lost the readable jobs: \(loaded.jobs.map(\.id))")
        #expect(loaded.job("browser.chrome")?.steps.map(\.done) == chrome.steps.map(\.done))
    }

    @Test func anUnreadableLedgerStartsEmpty() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "import-jobs-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("{not json".utf8).write(to: url)
        #expect(ImportJobLedger.load(from: url).jobs.isEmpty)
    }

    static func install(add: Int, differs: Int, steps: Int = 0) -> ImportFinding {
        ImportFinding(id: ImportFinding.installID("com.cmuxterm.app.nightly"), kind: .cmuxInstall, name: "cmux NIGHTLY", count: nil,
                      install: InstallImportCounts(key: "com.cmuxterm.app.nightly", add: add, differs: differs, steps: steps),
                      bundleID: "com.cmuxterm.app.nightly")
    }

    /// Another cmux install: Import adds only, Replace Differing… is its own button, and a row with
    /// nothing to add offers only Replace.
    @Test func anotherInstallOffersImportAndASeparateReplace() throws {
        let card = try #require(Self.deck([Self.install(add: 12, differs: 3)]).cards().first)
        #expect(card.kind == .cmuxInstall && card.app == "com.cmuxterm.app.nightly")
        #expect(card.primary?.action == .start)
        #expect(card.secondary.map(\.action) == [.replace, .dismiss])
        #expect(card.facts.contains("12") && card.facts.contains("3"))
        let onlyDiffers = try #require(Self.deck([Self.install(add: 0, differs: 2)]).cards().first)
        #expect(onlyDiffers.primary == nil && onlyDiffers.secondary.map(\.action) == [.replace, .dismiss])
        let onlyAdds = try #require(Self.deck([Self.install(add: 0, differs: 0, steps: 1)]).cards().first)
        #expect(onlyAdds.primary?.action == .start && onlyAdds.secondary.map(\.action) == [.dismiss])
    }

    @Test func anInstallCardIdCarriesItsKey() {
        #expect(ImportFinding.installKey(ImportFinding.installID("dev.cmux.tag")) == "dev.cmux.tag")
        #expect(ImportFinding.installKey("cmux.classic") == nil && ImportFinding.installKey("cmux.install.") == nil)
    }

    /// A finished Import that kept differing values still offers Replace; a Replace job does not, and says so.
    @Test func aFinishedInstallImportOffersReplaceOnlyWhenItKeptValues() throws {
        let finding = Self.install(add: 0, differs: 3)
        var kept = ImportJob(install: "com.cmuxterm.app.nightly", name: "cmux NIGHTLY", replace: false, now: Self.now)
        kept.finishedStep(0, counts: ImportCounts(), now: Self.now)
        let afterImport = try #require(Self.deck([finding], jobs: ImportJobLedger(jobs: [kept])).cards().first)
        #expect(afterImport.state == .done && afterImport.secondary.map(\.action) == [.replace, .hide])
        var replaced = ImportJob(install: "com.cmuxterm.app.nightly", name: "cmux NIGHTLY", replace: true, now: Self.now)
        replaced.finishedStep(0, counts: ImportCounts(), now: Self.now)
        let afterReplace = try #require(Self.deck([finding], jobs: ImportJobLedger(jobs: [replaced])).cards().first)
        #expect(afterReplace.secondary.map(\.action) == [.hide])
        #expect(afterReplace.status == ImportSuggestionStrings.doneInstallReplaced)
        // Its name stays once no read lists the install.
        #expect(Self.deck([], jobs: ImportJobLedger(jobs: [replaced])).cards().first?.title == "cmux NIGHTLY")
    }
}
