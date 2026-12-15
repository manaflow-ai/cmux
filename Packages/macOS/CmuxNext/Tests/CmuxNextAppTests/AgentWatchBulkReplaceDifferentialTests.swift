@testable import CmuxNextAgentActivity
@testable import CmuxNextAgentLanes
@testable import CmuxNextBridge
import CmuxNextDaemon
import Foundation
import Observation
import Testing

/// Differential verification of #84088's fast paths (fastpath-verify, Leo 2026-12-15: "there's more wrt optimizing
/// and good code and verification"): the single-pass ``AgentWatchPage/init(result:)``, the bulk
/// ``AgentTurnStateStore/replace(states:lastMessages:muted:titles:generatedTitles:sessionNames:identities:details:source:peers:keeping:keepingPeers:only:)``
/// and ``AgentLaneStore/replaceIfChanged(_:)`` against the per-record code they replaced, kept below as the oracle.
/// Seeded (FastpathSplitMix64) random page sequences: removals, reorders, duplicate ids, peer rows, family links, last-message
/// changes, kept sessions and kept peer rows, follows (`only`), pushes between pages. `CMUX_FASTPATH_ITERATIONS` sets
/// the sequence count (PR CI default small; the scheduled fleet job raises it), `CMUX_FASTPATH_SEED` replays one seed.
@MainActor
struct AgentWatchBulkReplaceDifferentialTests {
    static let iterations = ProcessInfo.processInfo.environment["CMUX_FASTPATH_ITERATIONS"].flatMap(Int.init) ?? 60
    static let fixedSeed = ProcessInfo.processInfo.environment["CMUX_FASTPATH_SEED"].flatMap(UInt64.init)
    static let stepsPerSequence = 24

    private nonisolated final class Flag: @unchecked Sendable { var tripped = false }

    // MARK: Page decode

    @Test func singlePassPageDecodeMatchesFieldDecoders() {
        for seed in Self.seeds(salt: 0xA11CE) {
            var rng = FastpathSplitMix64(seed: seed)
            let result = FastpathWatchGen.result(&rng, ids: FastpathWatchGen.ids(&rng))
            let page = AgentWatchPage(result: result)
            let oracle = FastpathLegacyWatchPage(result: result)
            let tag = Comment(rawValue: "seed \(seed)")
            #expect(page.states == oracle.states, tag)
            #expect(page.lastMessages == oracle.lastMessages, tag)
            #expect(page.muted == oracle.muted, tag)
            #expect(page.titles == oracle.titles, tag)
            #expect(page.generatedTitles == oracle.generatedTitles, tag)
            #expect(page.details == oracle.details, tag)
            #expect(page.lanes == oracle.lanes, tag)
            #expect(page.startedBy == oracle.startedBy, tag)
            #expect(page.sessionNames == oracle.sessionNames, tag)
            #expect(page.identities == oracle.identities, tag)
            #expect(page.peers == oracle.peers, tag)
        }
    }

    // MARK: AgentTurnStateStore bulk replace

    @Test func bulkReplaceMatchesPerRecordOracleAndObserversFireForChangedRecordsOnly() {
        for seed in Self.seeds(salt: 0x5EED) {
            var rng = FastpathSplitMix64(seed: seed)
            let fast = AgentTurnStateStore()
            let oracle = AgentTurnStateStore()
            var fastEnded: [String] = []
            var oracleEnded: [String] = []
            fast.onTurnEnded = { fastEnded.append($0) }
            oracle.onTurnEnded = { oracleEnded.append($0) }
            let pool = FastpathWatchGen.ids(&rng)
            for step in 0..<Self.stepsPerSequence {
                let tag = Comment(rawValue: "seed \(seed) step \(step)")
                fastEnded.removeAll()
                oracleEnded.removeAll()
                let before = Self.snapshot(fast)
                let fired = Self.observeRecords(fast)
                let storeFired = Self.observeStore(fast)
                let revisions = (fast.stateRevision, oracle.stateRevision)
                switch rng.below(10) {
                case 0:
                    // A push between pages: both stores take the same per-session write.
                    let id = rng.pick(pool)
                    let summary = FastpathWatchGen.summary(&rng, id: id)
                    for store in [fast, oracle] { Self.push(summary, into: store) }
                case 1:
                    let id = rng.pick(pool)
                    fast.sessionEnded(id)
                    oracle.sessionEnded(id)
                default:
                    let source = rng.below(4) == 0 ? "host-b" : AgentTurnStateStore.localSource
                    let keeping = Set(pool.filter { _ in rng.below(12) == 0 })
                    var keepingPeers: [String: Set<String>] = [:]
                    for id in pool where rng.below(10) == 0 {
                        keepingPeers[id] = Set(FastpathWatchGen.peerNames.filter { _ in rng.chance() })
                    }
                    let follows = rng.below(4) == 0
                    let only: Set<String>? = follows ? Set(pool.filter { _ in rng.below(3) == 0 }) : nil
                    let listed = only.map { only in pool.filter { only.contains($0) && rng.below(4) != 0 } } ?? pool.filter { _ in rng.below(5) != 0 }
                    let page = AgentWatchPage(result: FastpathWatchGen.result(&rng, ids: listed))
                    fast.replace(states: page.states, lastMessages: page.lastMessages, muted: page.muted, titles: page.titles,
                                 generatedTitles: page.generatedTitles, sessionNames: page.sessionNames, identities: page.identities,
                                 details: page.details, source: source, peers: page.peers, keeping: keeping,
                                 keepingPeers: keepingPeers, only: only)
                    fast.replaceStartedBy(page.startedBy, source: source, keeping: keeping, only: only)
                    oracle.legacyReplace(states: page.states, lastMessages: page.lastMessages, muted: page.muted, titles: page.titles,
                                         generatedTitles: page.generatedTitles, sessionNames: page.sessionNames,
                                         identities: page.identities, details: page.details, source: source, peers: page.peers,
                                         keeping: keeping, keepingPeers: keepingPeers, only: only)
                    oracle.legacyReplaceStartedBy(page.startedBy, source: source, keeping: keeping, only: only)
                }
                Self.expectSameStore(fast, oracle, tag)
                #expect(fastEnded.sorted() == oracleEnded.sorted(), tag)
                // The fast path bumps the revision once per page, the per-record code once per changed record: a reader
                // follows the number, so what must agree is whether it moved.
                #expect((fast.stateRevision != revisions.0) == (oracle.stateRevision != revisions.1), tag)
                let after = Self.snapshot(fast)
                let changed = Set(before.keys.filter { before[$0] != after[$0] && after[$0] != nil })
                    .union(before.keys.filter { after[$0] == nil && before[$0] != RecordFacts() })
                #expect(Set(fired.compactMap { $0.value.tripped ? $0.key : nil }) == changed, tag)
                #expect(storeFired.working.tripped == (fast.workingSessions != storeFired.workingBefore), tag)
                #expect(storeFired.archived.tripped == (fast.archivedChats.byID != storeFired.archivedBefore), tag)
            }
        }
    }

    /// A pushed session's lane as the feed writes it (the store-level push path both stores share).
    private static func push(_ summary: [String: Any], into store: AgentTurnStateStore) {
        guard let id = summary["sessionId"] as? String else { return }
        let peer = AgentPeerRow.of(summary: summary)
        store.apply(session: id, sessionName: AgentTurnStates.sessionName(summary), state: AgentTurnState.of(summary: summary),
                    lastMessage: AgentTurnStates.lastMessage(summary), muted: AgentTurnStates.muted(summary),
                    title: AgentTurnStates.title(summary), generatedTitle: AgentTurnStates.title(summary, includingPrompt: false),
                    identity: AgentSessionIdentity.of(summary: summary), detail: AgentChatDetail.of(summary: summary),
                    peer: peer, peerName: peer?.name)
    }

    /// Every observed fact of a record (and what a reader of it sees), plus the unobserved ones the page writes.
    nonisolated struct RecordFacts: Equatable {
        var state: AgentTurnState?
        var peers: [String: AgentPeerRow] = [:]
        var lastMessage: String?
        var muted = false
        var title: String?
        var generatedTitle: String?
        var sessionName: String?
        var identity: AgentSessionIdentity?
        var detail: AgentChatDetail?
    }

    private static func facts(_ record: AgentTurnStateStore.Session) -> RecordFacts {
        RecordFacts(state: record.state, peers: record.peers, lastMessage: record.lastMessage, muted: record.muted,
                    title: record.title, generatedTitle: record.generatedTitle, sessionName: record.sessionName,
                    identity: record.identity, detail: record.detail)
    }

    private static func snapshot(_ store: AgentTurnStateStore) -> [String: RecordFacts] {
        store.sessions.mapValues(facts)
    }

    private static func observeRecords(_ store: AgentTurnStateStore) -> [String: Flag] {
        var flags: [String: Flag] = [:]
        for (id, record) in store.sessions {
            let flag = Flag()
            withObservationTracking { _ = facts(record) } onChange: { flag.tripped = true }
            flags[id] = flag
        }
        return flags
    }

    private static func observeStore(_ store: AgentTurnStateStore)
        -> (working: Flag, workingBefore: Int, archived: Flag, archivedBefore: [String: AgentTurnStateStore.ArchivedChat]) {
        let working = Flag()
        withObservationTracking { _ = store.workingSessions } onChange: { working.tripped = true }
        let archived = Flag()
        withObservationTracking { _ = store.archivedChats.byID } onChange: { archived.tripped = true }
        return (working, store.workingSessions, archived, store.archivedChats.byID)
    }

    /// The stores agree on every record a reader can tell from no record (the per-record code also left empty records
    /// behind for ids a page did not list, which read as no record), and on every unobserved fact the page writes.
    private static func expectSameStore(_ fast: AgentTurnStateStore, _ oracle: AgentTurnStateStore, _ tag: Comment) {
        let fastIDs = Set(fast.sessions.filter { !$0.value.isBlank }.keys)
        let oracleIDs = Set(oracle.sessions.filter { !$0.value.isBlank }.keys)
        #expect(fastIDs == oracleIDs, tag)
        for id in fastIDs.intersection(oracleIDs) {
            guard let a = fast.sessions[id], let b = oracle.sessions[id] else { continue }
            let where_ = Comment(rawValue: "\(tag.rawValue) id \(id)")
            #expect(facts(a) == facts(b), where_)
            #expect(a.source == b.source, where_)
            #expect(a.startedBy == b.startedBy, where_)
            #expect(timeline(a) == timeline(b), where_)
        }
        #expect(fast.workingSessions == oracle.workingSessions, tag)
        #expect(fast.archivedChats.byID == oracle.archivedChats.byID, tag)
    }

    /// A record's moments without their wall-clock times (a moment with no acpmux time takes the clock's).
    private static func timeline(_ record: AgentTurnStateStore.Session) -> [String] {
        record.timeline.events.map { "\($0.kind)|\($0.text ?? "")|\($0.isNotice)" }
    }

    /// Worst case (scripts/measure/worst-case-inputs.md): 10,000 sessions laid on an empty store, then a full rewrite
    /// (a fresh random summary for every session), then an empty page (every session ends). Same store as
    /// the per-record oracle after each, with both timings printed.
    @Test func tenThousandRecordFullReplaceRewriteAndRemovalMatchOracle() {
        var rng = FastpathSplitMix64(seed: 0x10_000)
        let ids = (0..<10_000).map { "s\($0)" }
        let fast = AgentTurnStateStore()
        let oracle = AgentTurnStateStore()
        let clock = ContinuousClock()
        for (round, ids) in [ids, ids, []].enumerated() {
            let page = AgentWatchPage(result: FastpathWatchGen.result(&rng, ids: ids))
            let fastTime = clock.measure {
                fast.replace(states: page.states, lastMessages: page.lastMessages, muted: page.muted, titles: page.titles,
                             generatedTitles: page.generatedTitles, sessionNames: page.sessionNames, identities: page.identities,
                             details: page.details, peers: page.peers)
            }
            let oracleTime = clock.measure {
                oracle.legacyReplace(states: page.states, lastMessages: page.lastMessages, muted: page.muted, titles: page.titles,
                                     generatedTitles: page.generatedTitles, sessionNames: page.sessionNames,
                                     identities: page.identities, details: page.details, peers: page.peers)
            }
            print("BENCH-WORST agent_watch_replace round=\(["load", "rewrite", "remove-all"][round]) sessions=\(ids.count) "
                + "legacy=\(oracleTime) fast=\(fastTime)")
            Self.expectSameStore(fast, oracle, Comment(rawValue: "round \(round)"))
        }
        #expect(fast.recordCount == 0)
    }

    // MARK: AgentLaneStore whole-map writes

    @Test func laneStoreWholeWritesMatchRecomputedIndexesAcrossRandomSequences() {
        for seed in Self.seeds(salt: 0x1A9E) {
            var rng = FastpathSplitMix64(seed: seed)
            let store = AgentLaneStore()
            var told: [String] = []
            let watcher = store.watchStates { told.append($0) }
            defer { store.removeStateWatcher(watcher) }
            let pool = FastpathWatchGen.ids(&rng)
            for step in 0..<Self.stepsPerSequence {
                let tag = Comment(rawValue: "seed \(seed) step \(step)")
                let before = store.lanes
                let revision = store.revision
                told.removeAll()
                let listed = pool.filter { _ in rng.below(5) != 0 }
                let page = AgentWatchPage(result: FastpathWatchGen.result(&rng, ids: listed))
                var whole = true
                switch rng.below(5) {
                case 0: store.lanes = page.lanes
                case 1:
                    whole = false
                    let id = rng.pick(pool)
                    store.set(id, page.lanes[id])
                case 2:
                    whole = false
                    let id = rng.pick(pool)
                    store.setIfChanged(id, page.lanes[id])
                case 3: store.replaceIfChanged(before) // the same map: no write at all
                default: store.replaceIfChanged(page.lanes)
                }
                let lanes = store.lanes
                #expect(store.waiting == Set(lanes.compactMap { $0.value.state == .input ? $0.key : nil }), tag)
                #expect(store.waitingSessions == store.waiting, tag)
                #expect(store.working == Set(lanes.compactMap { $0.value.state == .working ? $0.key : nil }), tag)
                #expect(store.workingSessions == store.working, tag)
                #expect(store.unread == Set(lanes.compactMap { $0.value.unread ? $0.key : nil }), tag)
                #expect(store.names == Set(lanes.values.map(\.name)), tag)
                let starts = Dictionary(lanes.values.compactMap { lane in lane.createdAt.map { (lane.name, $0) } }, uniquingKeysWith: max)
                #expect(store.sessionStarts == starts, tag)
                #expect((store.revision != revision) == (lanes != before), tag)
                if whole {
                    #expect(Set(store.chiefParticipants.keys) == Set(ChiefOwnershipIndex(lanes).participants.keys), tag)
                    let changedStates = Set(lanes.keys.filter { before[$0]?.state != lanes[$0]?.state })
                        .union(before.keys.filter { lanes[$0] == nil })
                    #expect(Set(told) == changedStates, tag)
                }
            }
        }
    }

    static func seeds(salt: UInt64) -> [UInt64] {
        if let fixedSeed { return [fixedSeed] }
        var rng = FastpathSplitMix64(seed: salt)
        return (0..<iterations).map { _ in rng.next() }
    }
}

// MARK: Generators

/// FastpathSplitMix64 (Steele, Lea, Flood 2014): a tiny seeded generator, so a failure names the seed that replays it.
nonisolated struct FastpathSplitMix64: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func below(_ n: Int) -> Int { Int(next() % UInt64(n)) }
    mutating func chance() -> Bool { next() & 1 == 0 }
    mutating func pick<T>(_ values: [T]) -> T { values[below(values.count)] }
}

/// Random `_acpmux/watch` session summaries shaped like acpmux's, biased toward the cases the decoders branch on.
nonisolated enum FastpathWatchGen {
    static let peerNames = ["peer-a", "peer-b", "peer-c"]
    static let indicators: [String?] = [nil, "input", "working", "failed", "lost", "done", "idle"]
    static let laneStates = ["working", "input", "idle", "failed", "lost", "bogus"]
    static let titleSources: [String?] = [nil, "harness", "generated", "adopted", "kept", "named", "prompt"]
    static let names: [String?] = [nil, "", "task-fix", "cloud-item-14", "claude", "claude-2", "claude-fork",
                                   "optchat-sub-2e448bc2", "dispatch-019a3f2e", "team/lane-x", "shared-name"]

    static func ids(_ rng: inout FastpathSplitMix64) -> [String] {
        (0..<(4 + rng.below(12))).map { "s\($0)" }
    }

    static func result(_ rng: inout FastpathSplitMix64, ids: [String]) -> [String: Any] {
        var sessions: [Any] = []
        for id in ids.shuffled(using: &rng) {
            sessions.append(summary(&rng, id: id))
            if rng.below(6) == 0 { sessions.append(summary(&rng, id: id)) } // duplicate id: last write wins per field
            if rng.below(5) == 0 { // a peer's row of the same id
                var row = summary(&rng, id: id)
                row["peer"] = rng.pick(peerNames)
                row["stale"] = rng.chance()
                sessions.append(row)
            }
        }
        if rng.below(8) == 0 { sessions.append(["indicator": "working"]) } // no sessionId
        if rng.below(8) == 0 { sessions.append("not a summary") }
        if rng.below(10) == 0 { sessions.append(["sessionId": 7, "indicator": "input"] as [String: Any]) } // a non-string id
        var result: [String: Any] = ["sessions": sessions]
        if rng.chance() { result["listSeq"] = rng.below(100) }
        return result
    }

    static func summary(_ rng: inout FastpathSplitMix64, id: String) -> [String: Any] {
        var row: [String: Any] = ["sessionId": id]
        if let indicator = rng.pick(indicators) { row["indicator"] = indicator }
        if rng.chance() { row["unread"] = rng.chance() }
        if let name = rng.pick(names) { row["name"] = name }
        if rng.chance() { row["harness"] = "claude" }
        if rng.below(4) == 0 { row["family"] = "claude" }
        if rng.chance() { row["title"] = rng.pick(["Fix the bug", "  ", "", "<chat>Run tests</chat>", "Ship #\(rng.below(9))"]) }
        if let source = rng.pick(titleSources) { row["titleSource"] = source }
        if rng.below(4) == 0 { row["formerNames"] = rng.chance() ? [String]() : ["Old \(rng.below(3))"] }
        if rng.below(4) == 0 { row["displayName"] = rng.pick(["Named", "  ", "Other"]) }
        if rng.chance() { row["lastPrompt"] = rng.pick(["please fix", "", "run it \(rng.below(5))"]) }
        if rng.chance() {
            row["lastMessage"] = ["role": rng.pick(["assistant", "user", "tool"]), "text": rng.pick(["Done", "", "Done \(rng.below(5))"])]
        }
        if rng.chance() { row["cwd"] = rng.pick(["/tmp/a", "/tmp/b", "/"]) }
        if rng.below(3) == 0 { row["model"] = rng.pick(["opus", "sonnet"]) }
        if rng.below(3) == 0 {
            row["turn"] = ["startedAt": 1_765_000_000_000 + rng.below(5), "prompt": rng.pick(["go", "again"]),
                           "notice": rng.below(4) == 0] as [String: Any]
        }
        if rng.below(4) == 0 { row["subagentsRunning"] = rng.below(3) }
        if rng.below(5) == 0 { row["commandsRunning"] = rng.below(2) }
        var tags: [String: Any] = [:]
        if rng.below(4) == 0 { tags["notifications"] = rng.chance() ? "muted" : "on" }
        if rng.below(4) == 0 { tags["archived"] = "true"; tags["archivedAt"] = "\(1_765_000_000_000 + rng.below(9))" }
        if rng.below(6) == 0 { tags["mux.children"] = "home-\(rng.below(2))"; tags["cmux.chief.participant"] = "chief-\(rng.below(2))" }
        if !tags.isEmpty { row["tags"] = tags }
        if rng.below(5) == 0 { row["startedBy"] = rng.pick(["s0", "s1", "s2", id, " "]) }
        if rng.below(6) == 0 { row["spawnedBy"] = rng.pick(["s3", ""]) }
        if rng.below(5) != 0 {
            var lane: [String: Any] = ["state": rng.pick(laneStates)]
            if rng.chance() { lane["since"] = 1_765_000_000_000 + rng.below(1000) }
            if rng.chance() { lane["title"] = rng.pick(["Lane", ""]) }
            if rng.below(4) == 0 { lane["step"] = "step \(rng.below(4))" }
            row["lane"] = lane
        }
        if rng.chance() { row["createdMs"] = 1_765_000_000_000 + rng.below(50) }
        return row
    }
}

// MARK: Oracle: the per-record code #84088 replaced

/// The watch page as the per-field decoders read it before the single pass (#84088's parent).
nonisolated struct FastpathLegacyWatchPage {
    var states = AgentTurnStates()
    var lastMessages: [String: String]
    var muted: Set<String>
    var titles: [String: String]
    var generatedTitles: [String: String]
    var details: [String: AgentChatDetail]
    var lanes: [String: AgentActivityLane]
    var startedBy: [String: String]
    var sessionNames: [String: String]
    var identities: [String: AgentSessionIdentity]
    var peers: [String: [String: AgentPeerRow]]

    init(result: [String: Any]) {
        states.reset(result)
        lastMessages = AgentTurnStates.lastMessages(result)
        muted = AgentTurnStates.muted(result: result)
        titles = AgentTurnStates.titles(result)
        generatedTitles = AgentTurnStates.titles(result, includingPrompt: false)
        details = AgentChatDetail.details(result)
        lanes = AgentTurnStateFeed.Message.lanes(result)
        startedBy = AgentTurnStateStore.startedBy(result)
        sessionNames = AgentTurnStates.sessionNames(result)
        identities = AgentSessionIdentity.identities(result)
        peers = AgentPeerRow.rows(result)
    }
}

extension AgentTurnStateStore {
    /// `replace(states:…)` as it was before #84088, verbatim but for one line marked below.
    func legacyReplace(states: AgentTurnStates, lastMessages: [String: String], muted: Set<String>,
                       titles: [String: String], generatedTitles: [String: String] = [:], sessionNames: [String: String] = [:],
                       identities: [String: AgentSessionIdentity] = [:], details: [String: AgentChatDetail],
                       source: String = AgentTurnStateStore.localSource, peers: [String: [String: AgentPeerRow]] = [:], keeping: Set<String> = [],
                       keepingPeers: [String: Set<String>] = [:], only: Set<String>? = nil) {
        let own: [String]
        let ids: Set<String>
        let isListed: (String) -> Bool
        if let only {
            own = only.filter { sessions[$0]?.source == source }
            ids = only
            isListed = { id in
                states[id] != nil || lastMessages[id] != nil || muted.contains(id) || titles[id] != nil
                    || generatedTitles[id] != nil || sessionNames[id] != nil || identities[id] != nil
                    || details[id] != nil || peers[id] != nil
            }
        } else {
            own = sessions.compactMap { $0.value.source == source ? $0.key : nil }
            let listed = Set(states.bySession.keys).union(lastMessages.keys).union(muted)
                .union(titles.keys).union(generatedTitles.keys).union(sessionNames.keys).union(identities.keys).union(details.keys).union(peers.keys)
            ids = listed.union(own)
            isListed = listed.contains
        }
        defer {
            for id in own where !isListed(id) && !keeping.contains(id) && keepingPeers[id] == nil { sessionEnded(id) }
        }
        for id in ids.union(keepingPeers.keys) {
            if !keeping.contains(id), keepingPeers[id] == nil {
                apply(session: id, sessionName: sessionNames[id], state: states[id], lastMessage: lastMessages[id], muted: muted.contains(id),
                      title: titles[id], generatedTitle: generatedTitles[id], identity: identities[id], detail: details[id], source: source)
            }
            var rows = peers[id] ?? [:]
            let existed = sessions[id].map { !$0.isBlank } ?? false
            let held = record(id)
            // Intended change of #84088: a record made for a page's peer rows alone is that page's watch's (the old code
            // left it `localSource`, so a mirrored watch's later page never ended it).
            if !existed { held.source = source }
            for name in keepingPeers[id] ?? [] { rows[name] = held.peers[name] }
            guard held.peers != rows else { continue }
            if held.peers.contains(where: { $0.value.state == .working && rows[$0.key]?.state != .working }) {
                turnEnded(id, folder: (details[id] ?? held.detail)?.cwd)
            }
            held.peers = rows
        }
    }

    /// `replaceStartedBy` as it was before #84088.
    func legacyReplaceStartedBy(_ links: [String: String], source: String = AgentTurnStateStore.localSource, keeping: Set<String> = [],
                                only: Set<String>? = nil) {
        if let only {
            for id in only where !keeping.contains(id) {
                let held = sessions[id].map { $0.source == source && $0.startedBy != nil } ?? false
                if held || links[id] != nil { setStartedBy(links[id], session: id, source: source) }
            }
            return
        }
        let own = sessions.compactMap { $0.value.source == source && $0.value.startedBy != nil ? $0.key : nil }
        for id in Set(own).union(links.keys) where !keeping.contains(id) { setStartedBy(links[id], session: id, source: source) }
    }
}
