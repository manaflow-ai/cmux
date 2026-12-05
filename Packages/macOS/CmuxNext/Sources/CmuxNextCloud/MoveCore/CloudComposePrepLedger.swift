public import Foundation

/// A Cloud compose's reserved machine, made ready for the compose's Send before the person presses it (Austin,
/// 2026-12-04: "we can prewarm and pre project the cloud machine when the user selects the folder or repo and cloud so
/// that before they send off the prompt we have something warm").
///
/// Picking Cloud reserves a machine for the compose (`cloud.reserve`); the reserve already links, dials and keys it
/// and warms an agent in its home folder, which serves a chat with no folder. A folder's chat still copied its folder
/// and started its agent cold after the Send (3.4 to 4.3 s for the agent alone, cmux#45953). Once the page says what
/// its Send would start with and the reserve has answered its machine, this runs the App's two steps on that machine:
/// ``Steps/copy`` (the folder, under a copy key of the prep's own) and then ``Steps/warm`` (the early agent prewarm
/// for the chat workspace the Send will open, keyed by ``tabKey(copyKey:)``).
///
/// The prep never stands in for the Send: the start still plans, binds the reservation under its own key and opens its
/// chat. Only two keys are the prep's (``Adopted``): the copy's, so the Send finds the folder already copied (a key of
/// its own, never the Send's: a ledger entry under the Send's key would read as a retry's pinned machine and skip the
/// reservation's bind), and the chat tab's, which the warmed agent is keyed by. A Send of another folder or on another
/// machine adopts nothing and runs as before; a prep that fails or is late costs the Send nothing but its own wait for
/// a copy already under way.
@MainActor
public final class CloudComposePrepLedger<Agent: Equatable & Sendable> {
    /// What a compose's Send would start with (the pane's checked `cloud.prepareCompose`): the compose's key, the
    /// chat's folder, the folder the copy uploads, and the agent the chips drew. Another agent on the same folder and
    /// machine prewarms again on the same copy.
    public struct Intent: Equatable, Sendable {
        public let composeKey: String
        public let folder: String
        public let uploadRoot: String
        public let agent: Agent
        public init(composeKey: String, folder: String, uploadRoot: String, agent: Agent) {
            (self.composeKey, self.folder, self.uploadRoot, self.agent) = (composeKey, folder, uploadRoot, agent)
        }
    }

    /// What a Send adopts from a prep that matches it.
    public struct Adopted: Equatable, Sendable {
        /// The copy's key (`cmux link start-chat copy --key`): a finished copy under it is the Send's, not copied again.
        public let copyKey: String
        /// The chat tab's key, which the warmed agent's workspace is keyed by (``tabKey(copyKey:)``).
        public let tabKey: String
    }

    /// One prep's work: the intent, its reserved machine, the copy key the prep owns and the account it runs for
    /// (``Steps/owner``).
    public struct Job: Sendable {
        public let intent: Intent
        public let machine: String
        public let copyKey: String
        public let owner: String
    }

    /// The copied folder's chat path on the machine and whether this Mac trusts its source.
    public struct Copied: Equatable, Sendable {
        public let chat: String
        public let trusted: Bool
        public init(chat: String, trusted: Bool) {
            (self.chat, self.trusted) = (chat, trusted)
        }
    }

    /// The App's side: whether a prep may run now, the signed-in account (a prep and its adoption are that account's
    /// only), the copy, and the agent prewarm. `copy` answers nil when it made no copy (the Send copies as before).
    /// `warm` calls `replace` right before it starts a prewarm (the previous one ends then) and answers how to cancel the
    /// one it started, or nil when it warmed nothing. `clock` and `changed` are ``CloudFolderChanges``: whether anything
    /// under the folder changed since the copy began.
    public struct Steps {
        public var allowed: @MainActor () -> Bool
        public var owner: @MainActor () -> String
        public var copy: @MainActor (Job) async -> Copied?
        public var warm: @MainActor (Job, Copied, _ replace: @escaping @MainActor () -> Void) async -> (@MainActor () -> Void)?
        public var log: @MainActor (String) -> Void
        public var clock: @MainActor () -> UInt64
        public var changed: @MainActor (_ folder: String, _ since: UInt64) async -> Bool

        public init(allowed: @escaping @MainActor () -> Bool, owner: @escaping @MainActor () -> String,
                    copy: @escaping @MainActor (Job) async -> Copied?,
                    warm: @escaping @MainActor (Job, Copied, _ replace: @escaping @MainActor () -> Void) async -> (@MainActor () -> Void)?,
                    log: @escaping @MainActor (String) -> Void,
                    clock: @escaping @MainActor () -> UInt64 = { CloudFolderChanges.now() },
                    changed: @escaping @MainActor (_ folder: String, _ since: UInt64) async -> Bool = { await CloudFolderChanges.changed($0, since: $1) }) {
            (self.allowed, self.owner, self.copy, self.warm, self.log) = (allowed, owner, copy, warm, log)
            (self.clock, self.changed) = (clock, changed)
        }
    }

    private struct Prep {
        var job: Job
        /// The folder-change clock when the copy began (``Steps/clock``).
        let since: UInt64
        var work: Task<Void, Never>?
        /// Whether the prewarm warmed the job's agent.
        var warmed = false
        var copied: Copied?
        var cancelWarm: (@MainActor () -> Void)?
    }

    private let steps: Steps
    /// The machine each compose's reserve answered.
    private var machines: [String: String] = [:]
    /// The latest intent per compose, kept until its machine is known.
    private var intents: [String: Intent] = [:]
    private var preps: [String: Prep] = [:]
    /// What each compose's Send took (``adopt``), so a retry of that Send gets the same copy and chat tab, never a second.
    private var taken: [String: (adopted: Adopted, machine: String, uploadRoot: String, chat: String, owner: String)] = [:]
    private let newKey: () -> String

    public init(_ steps: Steps, newKey: @escaping () -> String = { UUID().uuidString.lowercased() }) {
        self.steps = steps
        self.newKey = newKey
    }

    // A generic main-actor class's isolated deinit crashes swift-frontend 6.3.3 in -O (guardrails generic-class-deinit);
    // its tasks end with their prep (``release(_:)``) or run out against a released ledger (`[weak self]`).
    nonisolated deinit {}

    /// The chat tab key a start uses for `copyKey`: cmux-tui's `Keys.tab` shape (`link/start_chat_cli.rs`), so the
    /// chat workspace (``CloudMachineWorkspace/chatKey(tabKey:)``) is named the way every start names one.
    public nonisolated static func tabKey(copyKey: String) -> String { "cloud-start-chat-\(copyKey)" }

    /// The reserve for `composeKey` answered with `machine`.
    public func reserved(_ composeKey: String, machine: String) {
        machines[composeKey] = machine
        if let intent = intents[composeKey] { begin(intent, machine: machine) }
    }

    /// What the compose's Send would start with now.
    public func prepare(_ intent: Intent) {
        guard steps.allowed() else { return }
        intents[intent.composeKey] = intent
        if let machine = machines[intent.composeKey] { begin(intent, machine: machine) }
    }

    /// The compose let its machine go (the page's release): its prep ends; what it copied stays with the machine,
    /// which the platform takes back.
    public func release(_ composeKey: String) {
        taken[composeKey] = nil
        machines[composeKey] = nil
        intents[composeKey] = nil
        end(composeKey)
    }

    /// Whether `job` is still its compose's prep (not released, not replaced by another folder or machine).
    public func isCurrent(_ job: Job) -> Bool { preps[job.intent.composeKey]?.job.copyKey == job.copyKey }

    /// The prep a Send with reservation `composeKey` takes when it starts `chat` (uploading `uploadRoot`) on `machine`:
    /// nil when there is none for them, for this account, or when its copy failed. The Send awaits a copy still under way
    /// here, so it never starts a second copy beside it. A copy of a folder that changed after the copy began is not
    /// taken: the Send copies the folder as it is now (the prep's copy under its key would never be copied again). A taken
    /// prep leaves the ledger: the chat owns its copy and warm agent now; a retry of the same Send gets the same keys.
    public func adopt(_ composeKey: String, uploadRoot: String, chat: String, machine: String) async -> Adopted? {
        if let was = taken[composeKey], was.machine == machine, was.uploadRoot == uploadRoot, was.chat == chat, was.owner == steps.owner() {
            return was.adopted
        }
        guard let prep = preps[composeKey], prep.job.machine == machine, prep.job.intent.uploadRoot == uploadRoot,
              prep.job.intent.folder == chat, prep.job.owner == steps.owner() else { return nil }
        if let work = prep.work { await work.value }
        guard let done = preps[composeKey], done.job.copyKey == prep.job.copyKey, done.copied != nil,
              done.job.owner == steps.owner() else { return nil }
        if await steps.changed(uploadRoot, done.since) {
            steps.log("the folder changed after the prep's copy began; the Send copies it again")
            if preps[composeKey]?.job.copyKey == prep.job.copyKey { release(composeKey) }
            return nil
        }
        guard preps[composeKey]?.job.copyKey == prep.job.copyKey else { return nil }
        steps.log("the Send takes the prep's copy\(done.warmed ? " and warm agent" : "")")
        (preps[composeKey], machines[composeKey], intents[composeKey]) = (nil, nil, nil)
        let adopted = Adopted(copyKey: prep.job.copyKey, tabKey: Self.tabKey(copyKey: prep.job.copyKey))
        taken[composeKey] = (adopted, machine, uploadRoot, chat, prep.job.owner)
        return adopted
    }

    private func end(_ composeKey: String) {
        guard let prep = preps.removeValue(forKey: composeKey) else { return }
        prep.work?.cancel()
        prep.cancelWarm?()
    }

    /// Copies `intent`'s folder to `machine` and warms its agent there. The same folder on the same machine keeps its
    /// copy: only another agent pick prewarms again.
    private func begin(_ intent: Intent, machine: String) {
        guard steps.allowed() else { return }
        let key = intent.composeKey, owner = steps.owner()
        if var prep = preps[key], prep.job.machine == machine, prep.job.intent.uploadRoot == intent.uploadRoot,
           prep.job.intent.folder == intent.folder, prep.job.owner == owner {
            guard prep.job.intent.agent != intent.agent else { return }
            let before = prep.work
            prep.job = Job(intent: intent, machine: machine, copyKey: prep.job.copyKey, owner: owner)
            prep.warmed = false
            // task-owner: preps[key].work; cancelled by release/end, awaited by a Send's adopt
            prep.work = Task { [weak self] in
                await before?.value
                await self?.warm(key)
            }
            preps[key] = prep
            return
        }
        end(key)
        let job = Job(intent: intent, machine: machine, copyKey: newKey(), owner: owner)
        preps[key] = Prep(job: job, since: steps.clock())
        // task-owner: preps[key].work; cancelled by release/end, awaited by a Send's adopt
        preps[key]?.work = Task { [weak self] in
            guard let self else { return }
            let began = ContinuousClock.now
            guard let copied = await self.steps.copy(job), !Task.isCancelled, self.isCurrent(job) else { return }
            preps[key]?.copied = copied
            self.steps.log("copied in \(CloudStartSteps.milliseconds(began.duration(to: .now))) ms")
            await self.warm(key)
        }
    }

    /// The early agent prewarm for the chat workspace the Send will open, for the prep's latest agent.
    private func warm(_ key: String) async {
        guard !Task.isCancelled, let prep = preps[key], let copied = prep.copied else { return }
        let job = prep.job
        let cancel = await steps.warm(job, copied) { [weak self] in
            guard let self, self.isCurrent(job) else { return }
            self.preps[key]?.cancelWarm?()
            self.preps[key]?.cancelWarm = nil
        }
        guard let cancel else { return }
        guard isCurrent(job), !Task.isCancelled else { return cancel() }
        preps[key]?.cancelWarm = cancel
        preps[key]?.warmed = true
    }
}
