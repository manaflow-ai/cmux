#if os(iOS) && canImport(ActivityKit)
@preconcurrency import ActivityKit
import CmuxMobileChief
import CmuxMobileFeed
import CmuxMobileModel
import CmuxMobileSurfaces
import Foundation
import Observation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "live-activity")

/// What the activity controller reads: the signed-in account's stores.
@MainActor
struct MacActivitySource {
    let store: AppStore
    let feed: FeedStore
    let chief: ChiefSession
    let settings: SettingsStore

    /// Reads, under observation, only what can change what an activity shows (each is a value
    /// that moves at most with a Mac's publish; the controller waits a second after a change).
    func observe() {
        _ = store.workspacesRevision
        _ = store.isOffline
        _ = store.teams
        _ = store.macData
        _ = feed.items
        _ = chief.isWorking
        _ = chief.openQuestion?.id
        _ = chief.macID
        _ = settings.notifyPreviews
        _ = settings.liveActivities
    }

    func input(now: Date, workingSince: [String: Date]) -> SurfaceSnapshotInput {
        var chiefTask: SurfaceSnapshotInput.ChiefTask?
        if let mac = chief.macID, !chief.runsInCloud {
            let live = chief.live
            chiefTask = .init(macID: mac, working: chief.isWorking, needsYou: chief.openQuestion != nil,
                              step: live?.activity ?? live?.step, since: live?.since)
        }
        return SurfaceSnapshotInput(now: now, signedIn: true, offline: store.isOffline, previews: settings.notifyPreviews,
                                    macs: store.teams.flatMap(\.macs), workspaces: store.workspaces, feed: feed.items,
                                    chief: chiefTask, workingSince: workingSince)
    }

    /// Macs whose agents the app reads live now (their list arrived).
    var knownMacs: Set<String> {
        Set(store.macData.keys.filter {
            switch store.macDataPhase($0) {
            case .live, .empty: true
            default: false
            }
        }.map(SurfaceSnapshotBuilder.macKey))
    }
}

/// The Live Activities (Lock Screen and Dynamic Island), one per Mac with agents at work or an
/// ask (`ActivityPlan`), kept in step with the app's stores while it runs and by the service's
/// pushes otherwise (PROTOCOL.md "Live Activities"). It hands each activity's push token, and the
/// push-to-start token, to `LiveActivityTokenBoard`, which the push registration sends.
@MainActor
final class MacActivityController {
    static let shared = MacActivityController()

    /// How long after a change the activities follow it: never on every publish of a Mac at work.
    static let settle: Duration = .seconds(1)
    /// A working activity shows as out of date after this long without an update.
    static let staleAfter: TimeInterval = 10 * 60
    /// An ask answered from an activity stays hidden this long, until the Feed says it is answered.
    static let answeredHold: TimeInterval = 60

    private var source: MacActivitySource?
    private let board = LiveActivityTokenBoard.shared
    private var pending: Task<Void, Never>?
    private var applying = false
    private var again = false
    /// Each tracked activity's token and state followers, by activity id.
    private var followers: [String: [Task<Void, Never>]] = [:]
    /// The activity whose token the board holds for each Mac.
    private var tokenOwner: [String: String] = [:]
    private var globalFollowers: [Task<Void, Never>] = []
    private var systemEnabled = ActivityAuthorizationInfo().areActivitiesEnabled
    private var workingSince: [String: Date] = [:]
    private var answered: [String: Date] = [:]
    /// The DEBUG demo owns the activities (`MacActivityDemo`): nothing here touches them.
    var demoActive = false

    private init() {}

    /// Signed in with live data: adopt what runs (also what the service started by push) and follow
    /// the stores from now on.
    func start(_ source: MacActivitySource) {
        guard !demoActive else { return }
        self.source = source
        generation &+= 1
        if globalFollowers.isEmpty { followSystem() }
        for activity in Activity<MacActivityAttributes>.activities { follow(activity) }
        observe()
        schedule(after: .zero)
    }

    /// Sign-out: every activity ends at once and no token of this account is sent for the next.
    func signedOut() {
        guard !demoActive else { return }
        source = nil
        generation &+= 1
        pending?.cancel()
        pending = nil
        workingSince = [:]
        answered = [:]
        board.reset()
        for tasks in followers.values { tasks.forEach { $0.cancel() } }
        followers = [:]
        tokenOwner = [:]
        globalFollowers.forEach { $0.cancel() }
        globalFollowers = []
        let running = Activity<MacActivityAttributes>.activities
        guard !running.isEmpty else { return }
        Task {
            for activity in running { await activity.end(nil, dismissalPolicy: .immediate) }
        }
    }

    /// The person answered `eventID` from an activity: its button leaves now, before the Feed
    /// hears the Mac's answer.
    func answered(eventID: String) {
        answered[eventID] = Date()
        let now = Date()
        for activity in Activity<MacActivityAttributes>.activities where activity.content.state.ask?.eventID == eventID {
            let state = activity.content.state.answered(now: now)
            Task { await activity.update(ActivityContent(state: state, staleDate: now.addingTimeInterval(Self.staleAfter))) }
        }
        schedule(after: Self.settle)
    }

    /// The ask an activity's buttons named, as the app's newest snapshot has it (for an open).
    private(set) var lastAsks: [String: SurfaceAsk] = [:]

    // MARK: Following

    private var enabled: Bool { systemEnabled && (source?.settings.liveActivities ?? false) }

    /// Moves on each start and sign-out: an older observation ends when it fires.
    private var generation = 0

    private func observe() {
        guard let source else { return }
        let generation = generation
        withObservationTracking {
            source.observe()
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.source != nil, self.generation == generation else { return }
                self.schedule(after: Self.settle)
                self.observe()
            }
        }
    }

    /// One apply a second at most: a change while one waits joins it.
    private func schedule(after delay: Duration) {
        guard pending == nil else { return }
        pending = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled, let self else { return }
            self.pending = nil
            await self.apply()
        }
    }

    private func followSystem() {
        let info = ActivityAuthorizationInfo()
        globalFollowers.append(Task { [weak self] in
            for await on in info.activityEnablementUpdates {
                guard let self else { return }
                self.systemEnabled = on
                self.schedule(after: .zero)
            }
        })
        // Started by the service's push while the app runs: followed like the app's own.
        globalFollowers.append(Task { [weak self] in
            for await activity in Activity<MacActivityAttributes>.activityUpdates {
                guard let self, !self.demoActive else { return }
                self.follow(activity)
            }
        })
        if let token = Activity<MacActivityAttributes>.pushToStartToken { setPushToStart(token) }
        globalFollowers.append(Task { [weak self] in
            for await token in Activity<MacActivityAttributes>.pushToStartTokenUpdates {
                guard let self else { return }
                self.setPushToStart(token)
            }
        })
    }

    private func setPushToStart(_ token: Data) {
        // Off: the service must not start one either.
        board.setPushToStart(enabled && source != nil ? token : nil)
    }

    private func follow(_ activity: Activity<MacActivityAttributes>) {
        let id = activity.id
        guard followers[id] == nil else { return }
        let macID = activity.attributes.macID
        let tokens = Task { [weak self] in
            for await token in activity.pushTokenUpdates {
                guard let self, self.source != nil else { return }
                self.tokenOwner[macID] = id
                self.board.setActivity(macID: macID, token: token)
            }
        }
        let states = Task { [weak self] in
            for await state in activity.activityStateUpdates where state == .ended || state == .dismissed {
                guard let self else { return }
                self.finished(id: id, macID: macID)
                return
            }
        }
        followers[id] = [tokens, states]
    }

    private func finished(id: String, macID: String) {
        followers.removeValue(forKey: id)?.forEach { $0.cancel() }
        guard tokenOwner[macID] == id else { return }
        tokenOwner[macID] = nil
        board.removeActivity(macID: macID)
    }

    // MARK: Applying

    private func apply() async {
        guard !applying else { again = true; return }
        applying = true
        defer {
            applying = false
            if again { again = false; schedule(after: Self.settle) }
        }
        guard let source else { return }
        let now = Date()
        guard enabled else {
            board.setPushToStart(nil)
            let running = Activity<MacActivityAttributes>.activities.filter { $0.activityState != .ended && $0.activityState != .dismissed }
            for activity in running { await activity.end(nil, dismissalPolicy: .immediate) }
            return
        }
        if let token = Activity<MacActivityAttributes>.pushToStartToken { board.setPushToStart(token) }
        var snapshot = SurfaceSnapshotBuilder.make(source.input(now: now, workingSince: workingSince))
        // An agent seen at work for the first time counts from now: read again with its clock.
        if noteWorking(snapshot, now: now) {
            snapshot = SurfaceSnapshotBuilder.make(source.input(now: now, workingSince: workingSince))
        }
        answered = answered.filter { now.timeIntervalSince($0.value) < Self.answeredHold }
        snapshot.asks.removeAll { answered[$0.eventID] != nil }
        lastAsks = Dictionary(snapshot.asks.map { ($0.eventID, $0) }, uniquingKeysWith: { first, _ in first })
        // No network: what the stores hold is old; the service's pushes keep the activities.
        guard snapshot.connection == .live else { return }
        let plan = ActivityPlan.make(from: snapshot, now: now)
        let all = Activity<MacActivityAttributes>.activities
        let running = all.filter { $0.activityState == .active || $0.activityState == .stale }
        let steps = ActivityDiff.make(plan: plan, running: running.map {
            ActivityDiff.Running(id: $0.id, macID: $0.attributes.macID, state: $0.content.state)
        }, knownMacs: source.knownMacs)
        for step in steps {
            switch step {
            case .request(let entry):
                // A finished activity of this Mac still lingering leaves for the new one.
                for old in all where old.attributes.macID == entry.attributes.macID && old.activityState == .ended {
                    await old.end(nil, dismissalPolicy: .immediate)
                }
                do {
                    let activity = try Activity.request(attributes: entry.attributes,
                                                        content: ActivityContent(state: entry.state, staleDate: staleDate(entry.state, now: now)),
                                                        pushType: .token)
                    follow(activity)
                    log.info("live activity: started for a Mac (\(entry.state.phase.rawValue, privacy: .public))")
                } catch {
                    log.error("live activity: request failed: \(String(describing: error), privacy: .public)")
                }
            case .update(let id, let state, let alert):
                guard let activity = all.first(where: { $0.id == id }) else { continue }
                let alertConfiguration = alert ? AlertConfiguration(
                    title: LocalizedStringResource(stringLiteral: activity.attributes.macName),
                    body: LocalizedStringResource(stringLiteral: state.headline), sound: .default) : nil
                await activity.update(ActivityContent(state: state, staleDate: staleDate(state, now: now)), alertConfiguration: alertConfiguration)
            case .end(let id, let state, let at):
                guard let activity = all.first(where: { $0.id == id }) else { continue }
                await activity.end(state.map { ActivityContent(state: $0, staleDate: nil) },
                                   dismissalPolicy: at.map { .after($0) } ?? .immediate)
            }
        }
    }

    private func staleDate(_ state: MacActivityAttributes.ContentState, now: Date) -> Date? {
        state.phase == .working ? now.addingTimeInterval(Self.staleAfter) : nil
    }

    /// When each agent was first seen at work (the island's timer), kept only while it works.
    /// True when an agent is new at work.
    private func noteWorking(_ snapshot: SurfaceSnapshot, now: Date) -> Bool {
        var next: [String: Date] = [:]
        var added = false
        for agent in snapshot.agents where agent.phase == .working {
            if let since = workingSince[agent.id] ?? agent.startedAt {
                next[agent.id] = since
            } else {
                next[agent.id] = now
                added = true
            }
        }
        workingSince = next
        return added
    }
}
#endif
