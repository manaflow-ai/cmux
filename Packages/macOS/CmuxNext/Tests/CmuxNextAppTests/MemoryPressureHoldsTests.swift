import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextBrowser
import CmuxNextCompat
import CmuxNextCrashReporting
import CmuxNextHibernation
@testable import CmuxNextPages
import Foundation
import Testing

/// Every hold that memory pressure puts on work made ahead ends from one place (2026-12-02 review of the New Tab spare
/// fix): the app's ``MemoryPressureEvents`` own the level. The kernel's normal event goes to some processes only, so a
/// hold that waited for it stayed for the run, and only a New Tab or a hibernation pass read the level again: a run that
/// opened no New Tab kept the WebKit spare and the other spares held. Now each holder asks the events at the moment it
/// would make something, the events read the level again while it is not normal, and a normal reading reaches every
/// holder in its one delivery. A reading that repeats the level hands nobody anything, so the memory report samples and
/// reports each level once.
///
/// The holders here are the real ones on one events object fed by a manual kernel source (`level` is what a read gives,
/// `send` is the kernel's event): the New Tab spare pool of a window, the WebKit spare of an engine, the page host pool
/// (Settings' spare) and the memory reporter. The WebKit and page host spares wait an hour for their idle moment, so the
/// test sees each one asked for (its deadline armed) and never builds a page.
@MainActor @Suite(.serialized, .timeLimit(.minutes(2)))
struct MemoryPressureHoldsTests {
    /// The footprint samples the reporter started (off the main thread) and the reports it sent.
    nonisolated final class Reports: Sendable {
        // Lock carve-out: the reporter samples and sends on a detached task; the test reads on main. O(1) sections.
        private let state = Mutex<(samples: Int, kinds: [MemoryPressureReport.Kind])>((0, []))

        var samples: Int { state.withLock { $0.samples } }
        var kinds: [MemoryPressureReport.Kind] { state.withLock { $0.kinds } }

        /// A sample below the high-footprint bar: a normal level sends no report.
        func sample() -> MemoryPressureSnapshot {
            state.withLock { $0.samples += 1 }
            return MemoryPressureSnapshot(footprintMegabytes: 64, topOwners: [], uptimeNanos: 0)
        }

        func sent(_ report: MemoryPressureReport) {
            state.withLock { $0.kinds.append(report.kind) }
        }
    }

    /// The New Tab rig and the other holders on its events.
    struct Holders {
        let spare: NewTabSparePressureTests.Rig
        let webKit: WebKitEngine
        let pageHosts: PageHostPool
        let reports: Reports

        var webKitSpare: WebKitSpareTab { webKit.spareTab }

        /// Every hold is on: no New Tab spare, no WebKit spare asked for, no page host spare asked for.
        var allHeld: Bool {
            spare.pool.spares.isEmpty && spare.pool.pressured && webKitSpare.state == "none"
                && !pageHosts.timer.isScheduled && !pageHosts.isBuilding && pageHosts.hostCount == 0
        }

        /// What each holder shows, for a failure's message.
        var report: String {
            """
            new tab spares \(spare.pool.spares.count) (memory_pressure \(spare.pool.pressured)), webkit spare \(webKitSpare.state), \
            page host deadline \(pageHosts.timer.isScheduled) building \(pageHosts.isBuilding) hosts \(pageHosts.hostCount), \
            levels handed out \(spare.record.levels), reads \(spare.source.reads), samples \(reports.samples), reports \(reports.kinds)
            """
        }
    }

    /// A WebKit tab of the engine and a page surface are likely (each spare's deadline is armed) and the New Tab spare is
    /// parked, all at a normal level; the reporter follows the same events, as `AppServices` wires it.
    private static func withHolders(_ body: (Holders) async throws -> Void) async throws {
        try await NewTabSparePressureTests.withParkedSpare { spare in
            var webKitPolicy = WebKitSpareTab.Policy()
            webKitPolicy.idleInput = .seconds(3600)
            let webKit = WebKitEngine(fileInput: NoFileInput(), stores: .inMemory(), spareTab: WebKitSpareTab(
                policy: webKitPolicy, activity: { 0 }, isTrackingMenu: { false }, memoryPressure: spare.events))
            var pagePolicy = PageHostPool.Policy()
            pagePolicy.idleInput = .seconds(3600)
            let pageHosts = PageHostPool(memoryPressure: spare.events, policy: pagePolicy, activity: { 0 }, isTrackingMenu: { false },
                                         engineDecision: { _, _ in PageEngineDecision(engine: .webKit) })
            let reports = Reports()
            // A roomy rate limit: a second report of one level would show here, not be swallowed by the limiter.
            let reporter = MemoryPressureReporter(limiter: MemoryPressureRateLimiter(capacity: 100), isEnabled: { true },
                                                  sink: { reports.sent($0) })
            let reporting = reporter.follow(spare.events, sample: { reports.sample() })
            defer {
                reporting.cancel()
                webKit.spareTab.drop()
                pageHosts.dropSpare()
            }
            pageHosts.follow(spare.window)
            pageHosts.noteLikely()
            webKit.spareTab.noteLikely()
            let holders = Holders(spare: spare, webKit: webKit, pageHosts: pageHosts, reports: reports)
            try #require(webKit.spareTab.state == "scheduled" && pageHosts.timer.isScheduled, "fixture: a spare was not asked for: \(holders.report)")
            try await body(holders)
        }
    }

    /// While the level stays at warning or critical, every holder wants its work again, more than once: a Cmd-T (its
    /// warm), a new WebKit tab, a page surface likely, and the kernel's event for the same level again. Each want reads
    /// the level (the source counts the reads), and none of those readings hands any holder anything: no spare is made
    /// or asked for, and the reporter starts no second footprint sample and sends no second report.
    @Test(arguments: [MemoryPressureLevel.warning, .critical])
    func repeatedReadingsUnderLastingPressureHandNobodyAnything(level: MemoryPressureLevel) async throws {
        try await Self.withHolders { holders in
            let (source, record) = (holders.spare.source, holders.spare.record)
            source.level = level
            source.send(level)
            try #require(holders.allHeld, "fixture: \(level) did not hold every spare: \(holders.report)")
            try await PasswordManagerRouteTests.until({ holders.reports.samples == 1 }, within: .seconds(10), report: { holders.report })
            let reads = source.reads, delivered = record.levels.count, made = record.made.count

            // Each round reads four times: the new WebKit tab twice (its take, then its `noteLikely`), the page surface
            // once, and the Cmd-T's warm once (at its quiet moment, after the others).
            for round in 1...2 {
                #expect(holders.spare.cmdT() == nil, "Cmd-T \(round) under \(level) found a spare")
                let tab = holders.webKit.makeWebKitTab()
                tab.close()
                holders.pageHosts.noteLikely()
                source.send(level) // the kernel repeats the level
                await NewTabSparePressureTests.until { source.reads >= reads + 4 * round }
            }
            #expect(source.reads >= reads + 8, "the wants did not read the level again (\(source.reads - reads) reads, 8 wanted)")
            // Conditions that must stay false: the wait runs its whole bound (three New Tab quiet-input windows).
            let quiet = holders.spare.pool.idleInput * 3 + .milliseconds(200)
            await NewTabSparePressureTests.until({ holders.reports.samples > 1 || record.levels.count > delivered || record.made.count > made }, within: quiet)
            #expect(record.levels.count == delivered, "a reading that repeated \(level) was handed out again: \(holders.report)")
            #expect(holders.reports.samples == 1 && holders.reports.kinds == [level == .critical ? .critical : .warning],
                    "the reporter sampled or reported \(level) again for a repeated reading: \(holders.report)")
            #expect(holders.allHeld && record.made.count == made, "a spare was made or asked for while the level was \(level): \(holders.report)")
        }
    }

    /// What the fan-out the browser hibernation hands each level to saw (`AppServices.memoryPressureDidChange`), what the
    /// events answered when it asked first, and what a plain subscriber got.
    final class Seen {
        var fanOut: [MemoryPressureLevel] = []
        var answers: [Bool] = []
        var levels: [MemoryPressureLevel] = []
    }

    /// A holder that asks during a delivery (2026-12-02 review of this change). The kernel's warning reaches browser
    /// hibernation, and its hand-off to the app's fan-out (`AppServices.memoryPressureDidChange`) asks the events first, as
    /// the release of the next Cmd-N's reservation does when it recycles that workspace's New Tab page; the kernel reads
    /// normal by then. The reading waits for the warning's round to end, so the fan-out gets warning, then normal, and
    /// every holder it drives ends at normal: workspace hibernation, the warm set's budget, browser hibernation. The
    /// question asked inside the delivery gets the level it read (normal: may warm).
    /// Before, the reading made a nested delivery that ended first, and the fan-out went on with warning: workspace
    /// hibernation planned for warning for the rest of the run, since every subscriber already had normal.
    @Test func aReadingDuringADeliveryReachesEveryHolderAfterIt() async throws {
        _ = NSApplication.shared
        let source = ManualMemoryPressureSource()
        source.level = .normal
        let services = AppServices(environment: AppEnvironment.current([:]), memoryPressureSource: source)
        let hibernation = services.makeBrowserHibernation()
        let fanOut = try #require(hibernation.onPressureChange, "fixture: the app did not hand hibernation's levels on")
        let seen = Seen()
        hibernation.onPressureChange = { level in
            seen.answers.append(services.memoryPressure.allowsWarming())
            seen.fanOut.append(level)
            fanOut(level)
        }
        hibernation.start() // reads normal, which hands on nothing
        let observation = services.memoryPressure.observe { seen.levels.append($0) }
        defer {
            observation.cancel()
            hibernation.stop()
            hibernation.onPressureChange = nil
            services.workspaceHibernation.stop()
        }
        try #require(services.memoryPressure.level == .normal && seen.fanOut.isEmpty, "fixture: the start level was handed on")

        source.send(.warning) // the kernel's warning, while a read finds normal

        let report = "fan-out \(seen.fanOut), answers \(seen.answers), subscriber \(seen.levels), workspace hibernation \(services.workspaceHibernation.pressure), browser hibernation \(hibernation.pressure)"
        #expect(seen.fanOut == [.warning, .normal], "the fan-out did not get the levels in order, ending at normal: \(report)")
        #expect(seen.answers.first == true, "the question asked in the warning's delivery did not get the normal it read: \(report)")
        #expect(services.workspaceHibernation.pressure == .normal, "workspace hibernation kept an older level: \(report)")
        #expect(hibernation.pressure == .normal && services.cache.warmBudget == WarmSetBudget.current(pressure: .normal),
                "browser hibernation or the warm set kept an older level: \(report)")
        #expect(services.memoryPressure.level == .normal && seen.levels.last == .normal && seen.levels.count == Set(seen.levels).count,
                "a subscriber did not end at normal, or got a level twice: \(report)")
    }

    /// What wants work again after the pressure: a new WebKit tab, or a page surface likely. Neither is a New Tab.
    nonisolated enum Want: String, CaseIterable, Sendable {
        case webKitTab, pageSurface
    }

    /// The kernel signals a warning, then goes back to normal with no event to the app. One want from a holder that is not
    /// the New Tab pool reads the level once, finds normal, and that one delivery ends every hold together: the WebKit
    /// spare and the page host spare are asked for again, the reporter notes normal, and the New Tab spare comes back
    /// with no Cmd-T. No other read follows (every holder now sees normal).
    @Test(arguments: Want.allCases)
    func oneNormalReadingFromAnyHolderEndsEveryHold(want: Want) async throws {
        try await Self.withHolders { holders in
            let (source, record, pool) = (holders.spare.source, holders.spare.record, holders.spare.pool)
            source.level = .warning
            source.send(.warning)
            try #require(holders.allHeld, "fixture: the warning did not hold every spare: \(holders.report)")
            try await PasswordManagerRouteTests.until({ holders.reports.samples == 1 }, within: .seconds(10), report: { holders.report })
            source.level = .normal // and no event: the kernel's normal event never comes
            let reads = source.reads, delivered = record.levels.count

            var tab: WebKitTab?
            switch want {
            case .webKitTab: tab = holders.webKit.makeWebKitTab()
            case .pageSurface: holders.pageHosts.noteLikely()
            }
            defer { tab?.close() }

            #expect(source.reads == reads + 1, "the \(want) want did not read the level exactly once (\(source.reads - reads) reads)")
            #expect(Array(record.levels.dropFirst(delivered)) == [.normal], "the normal reading was not handed out once: \(holders.report)")
            #expect(holders.webKitSpare.state == "scheduled", "the WebKit spare was still held after the \(want) read normal: \(holders.report)")
            #expect(holders.pageHosts.timer.isScheduled, "the page host spare was still held after the \(want) read normal: \(holders.report)")
            #expect(!pool.pressured, "the New Tab pool still holds the pressure: \(holders.report)")
            await NewTabSparePressureTests.until { pool.spare != nil && holders.reports.samples == 2 }
            #expect(pool.spare != nil, "the New Tab spare did not come back without a Cmd-T: \(holders.report)")
            #expect(holders.reports.samples == 2 && holders.reports.kinds == [.warning],
                    "the reporter did not note normal once (a small footprint at normal sends nothing): \(holders.report)")
            #expect(source.reads == reads + 1, "a holder read the level again once it was normal (\(source.reads - reads) reads)")
        }
    }

    /// Readings and events in a row, each level several times: the reporter samples and reports each change once.
    /// Warning (the event, the event again, a read), critical (a read, the event), normal (a holder's read, the event),
    /// then a warning again: four changes, four samples, and a report for each pressured one.
    @Test func theReporterNotesEachDistinctLevelOnce() async throws {
        try await Self.withHolders { holders in
            let (source, events, reports) = (holders.spare.source, holders.spare.events, holders.reports)
            source.level = .warning
            source.send(.warning)
            source.send(.warning)
            events.refresh()
            #expect(holders.spare.cmdT() == nil) // its warm reads warning again
            source.level = .critical
            events.refresh()
            source.send(.critical)
            source.level = .normal
            holders.pageHosts.noteLikely() // a holder's want reads normal
            source.send(.normal)
            events.refresh()
            source.level = .warning
            source.send(.warning)
            try await PasswordManagerRouteTests.until({ reports.samples >= 4 && reports.kinds.count >= 3 }, within: .seconds(10), report: { holders.report })
            // A condition that must stay false: the wait runs its whole bound (the Cmd-T's warm runs in it).
            await NewTabSparePressureTests.until({ reports.samples > 4 || reports.kinds.count > 3 }, within: holders.spare.pool.idleInput * 3 + .milliseconds(200))
            #expect(reports.samples == 4, "the reporter sampled \(reports.samples) times for four level changes: \(holders.report)")
            // The samples run on detached tasks, in any order.
            #expect(reports.kinds.map(\.rawValue).sorted() == ["critical", "warning", "warning"],
                    "the reporter did not report each pressured change once: \(holders.report)")
        }
    }
}
