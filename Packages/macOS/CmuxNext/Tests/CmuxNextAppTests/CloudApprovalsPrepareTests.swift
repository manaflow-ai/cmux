import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextRemote
import Foundation
import os
import Testing

/// Cloud's pre-chat approval preparation follows the same typed safe-to-restart signal as the
/// remote daemon start. Failures stay on the unkeyed start path so a busy or shared machine can
/// still show its normal restart notice.
@Suite(.serialized)
struct CloudApprovalsPrepareTests {
    private actor Counter {
        var value = 0

        func increment() { value += 1 }
        func read() -> Int { value }
    }

    @Test func anIdleMachineRunsTheKeyedStartOnce() async {
        let machine = "cloud-approvals-idle-\(UUID().uuidString)"
        let starts = Counter()
        let prepared = await RemoteApprovalPreparations.shared.prepare(
            machine: machine,
            daemonSaidSafe: true, held: false,
            idle: { true },
            restart: {
                await starts.increment()
                return true
            })

        #expect(prepared)
        #expect(await starts.read() == 1)
    }

    @Test func aBusyMachineDoesNotRestart() async {
        let machine = "cloud-approvals-busy-\(UUID().uuidString)"
        let starts = Counter()
        let prepared = await RemoteApprovalPreparations.shared.prepare(
            machine: machine,
            daemonSaidSafe: false, held: false,
            idle: { false },
            restart: {
                await starts.increment()
                return true
            })

        #expect(!prepared)
        #expect(await starts.read() == 0)
    }

    /// A start's early read beside its connect keeps its busy answer: the read after the connect (cmux's start used to ask
    /// again, a second 1 to 3 s provider exec) reads nothing and starts unkeyed.
    @Test func anEarlyBusyReadIsNotAskedAgainAfterTheConnect() async {
        let machine = "cloud-approvals-early-\(UUID().uuidString)"
        let starts = Counter(), reads = Counter()
        let early = await RemoteApprovalPreparations.shared.prepare(
            machine: machine, daemonSaidSafe: false, held: false,
            idle: { await reads.increment(); return false },
            restart: { await starts.increment(); return true })
        let after = await RemoteApprovalPreparations.shared.prepare(
            machine: machine, daemonSaidSafe: false, held: false,
            idle: { await reads.increment(); return true },
            restart: { await starts.increment(); return true })

        #expect(!early)
        #expect(!after)
        #expect(await reads.read() == 1)
        #expect(await starts.read() == 0)
    }

    /// The kept answer (the default): a second start within the minute reads nothing and starts unkeyed.
    @Test func aKeptBusyAnswerIsNotReadAgain() async {
        let machine = "cloud-approvals-kept-\(UUID().uuidString)"
        let reads = Counter()
        _ = await RemoteApprovalPreparations.shared.prepare(
            machine: machine, daemonSaidSafe: false, held: false,
            idle: { await reads.increment(); return false }, restart: { true })
        let again = await RemoteApprovalPreparations.shared.prepare(
            machine: machine, daemonSaidSafe: false, held: false,
            idle: { await reads.increment(); return true }, restart: { true })

        #expect(!again)
        #expect(await reads.read() == 1)
    }

    @Test func aKeyedStartFailureFallsBackWithoutThrowing() async {
        let machine = "cloud-approvals-failure-\(UUID().uuidString)"
        let starts = Counter()
        let prepared = await RemoteApprovalPreparations.shared.prepare(
            machine: machine,
            daemonSaidSafe: true, held: false,
            idle: { true },
            restart: {
                await starts.increment()
                return false
            })

        #expect(!prepared)
        #expect(await starts.read() == 1)
    }

    /// The backend can finish keyed-start and person_holds *after* the Cloud account switched.
    /// A second switch back to the same account must also reject that earlier in-flight work.
    @MainActor
    @Test func anOldAccountOrAnOldEpochCannotBindAnApprovalKey() throws {
        let machine = "cloud-approvals-scope-\(UUID().uuidString)"
        let instance = "creator-daemon"
        let key = try #require(AcpmuxSecretKey())
        defer { AcpmuxRemotePersonKeys.shared.drop(machine: machine) }
        let originalAccount: [String?] = ["creator", "shared-team"]
        var currentAccount = originalAccount
        var epoch = 1
        let epochAtStart = epoch
        var connected = true
        let stillCurrent = {
            currentAccount == originalAccount && epoch == epochAtStart && connected
        }

        currentAccount = ["teammate", "shared-team"]
        #expect(!AcpmuxRemotePersonKeys.shared.bind(machine: machine, instance: instance, key: key, if: stillCurrent))
        #expect(AcpmuxRemotePersonKeys.shared.key(machine: machine, instance: instance) == nil)

        currentAccount = originalAccount
        epoch += 1 // the original person came back after the other account
        #expect(!AcpmuxRemotePersonKeys.shared.bind(machine: machine, instance: instance, key: key, if: stillCurrent))
        #expect(AcpmuxRemotePersonKeys.shared.key(machine: machine, instance: instance) == nil)

        epoch = epochAtStart
        connected = false // the originating machine session was retired
        #expect(!AcpmuxRemotePersonKeys.shared.bind(machine: machine, instance: instance, key: key, if: stillCurrent))
        connected = true
        #expect(AcpmuxRemotePersonKeys.shared.bind(machine: machine, instance: instance, key: key, if: stillCurrent))
        #expect(AcpmuxRemotePersonKeys.shared.key(machine: machine, instance: instance) === key)
    }

    /// A start turning approvals on ahead of its chat, on a machine whose run already holds this app's key: nothing restarts.
    @Test func aMachineThatHoldsTheKeyIsNotRestartedAgain() async {
        let machine = "cloud-approvals-held-\(UUID().uuidString)"
        let starts = Counter()
        let prepared = await RemoteApprovalPreparations.shared.prepare(machine: machine, daemonSaidSafe: false, held: true, idle: { true }) {
            await starts.increment()
            return true
        }
        #expect(prepared)
        #expect(await starts.read() == 0)
    }

    /// A start that finds another's preparation in flight (a warm spare's key-ahead) waits its budget, not the preparation.
    @Test func aJoinerWaitsOnlyItsBudgetOnAnotherPreparation() async {
        let machine = "cloud-approvals-join-\(UUID().uuidString)"
        let slow = Task { await RemoteApprovalPreparations.shared.run(machine: machine, keepBusy: false) { try? await Task.sleep(for: .seconds(3)); return true } }
        try? await Task.sleep(for: .milliseconds(100))
        let began = ContinuousClock.now
        let joined = await RemoteApprovalPreparations.shared.prepare(machine: machine, daemonSaidSafe: true, held: false, joinBudget: .milliseconds(200), idle: { true }, restart: { true })
        #expect(!joined)
        #expect(ContinuousClock.now - began < .seconds(2))
        #expect(await slow.value) // the owner's preparation was not cancelled
    }

    /// A start gave up on a preparation still reading status: that preparation restarts nothing after (the chat is on it).
    @Test func aPreparationAStartGaveUpOnDoesNotRestart() async {
        let machine = "cloud-approvals-gaveup-\(UUID().uuidString)"
        let restarts = Counter()
        let owner = Task { await RemoteApprovalPreparations.shared.prepare(machine: machine, daemonSaidSafe: false, held: false,
            idle: { try? await Task.sleep(for: .seconds(1)); return true }, restart: { await restarts.increment(); return true }) }
        try? await Task.sleep(for: .milliseconds(100))
        let joined = await RemoteApprovalPreparations.shared.prepare(machine: machine, daemonSaidSafe: false, held: false, joinBudget: .milliseconds(200),
                                                                     idle: { true }, restart: { true })
        #expect(!joined)
        #expect(await owner.value == false)
        #expect(await restarts.read() == 0)
    }

    /// A start that joins a preparation already in its keyed restart waits it out: a chat started then would die with the daemon.
    @Test func aStartWaitsOutARestartThatBegan() async {
        let machine = "cloud-approvals-restarting-\(UUID().uuidString)"
        let owner = Task { await RemoteApprovalPreparations.shared.prepare(machine: machine, daemonSaidSafe: true, held: false,
            idle: { true }, restart: { try? await Task.sleep(for: .seconds(1)); return true }) }
        try? await Task.sleep(for: .milliseconds(100))
        let joined = await RemoteApprovalPreparations.shared.prepare(machine: machine, daemonSaidSafe: true, held: false, joinBudget: .milliseconds(200),
                                                                     idle: { true }, restart: { true })
        #expect(joined)
        #expect(await owner.value)
    }

    @Test func aStatusReadPastItsBudgetGivesNoAnswer() async {
        let idle: Bool? = await RemoteApprovalPreparations.bounded(.milliseconds(100)) { try? await Task.sleep(for: .seconds(5)); return true }
        #expect(idle == nil)
        let quick: Bool? = await RemoteApprovalPreparations.bounded(.seconds(5)) { true }
        #expect(quick == true)
    }

    /// The daemon refuses a keyed start as safe to restart: a Cloud start (`restartsInStart` false) goes unkeyed with no 15 s restart.
    @Test(arguments: [false, true])
    func aCloudStartNeverRunsTheKeyedRestartInTheStartStep(restartsInStart: Bool) async throws {
        let prepared = Counter(), starts = Counter()
        let machine = "cloud-approvals-coordinator-\(UUID().uuidString)"
        let approvals = AgentPaneRemoteApprovals(machineID: machine, label: "m", restart: { nil }, prepare: { _ in await prepared.increment(); return true })
        let started: String = try await AgentRemoteStartCoordinator(approvals: approvals, servesKeyedReason: true, restartsInStart: restartsInStart)
            .keyedStart(nil, nil, nil, proceed: {}, start: { _, _, _, key in
                await starts.increment()
                if key != nil { throw AgentRemoteStartRefusal(code: AgentSessionAttachError.needsKeyedStart, machine: machine, keyedRestartSafe: true) }
                return "unkeyed"
            })
        #expect(started == "unkeyed")
        #expect(await prepared.read() == (restartsInStart ? 1 : 0))
        #expect(await starts.read() == (restartsInStart ? 2 : 1))
    }

    /// A Cloud start this app holds no key for goes unkeyed in one try: the keyed try is always refused there, and
    /// skipping it saves a whole start (folder read, credential read, start dial, refusal) per chat. A held run still tries keyed.
    @Test(arguments: [false, true])
    func aCloudStartWithNoHeldKeyStartsUnkeyedInOneTry(held: Bool) async throws {
        let starts = Counter()
        let machine = "cloud-approvals-unheld-\(UUID().uuidString)"
        if held, let secret = AcpmuxSecretKey() { AcpmuxRemotePersonKeys.shared.bind(machine: machine, instance: "run-1", key: secret) }
        defer { AcpmuxRemotePersonKeys.shared.drop(machine: machine) }
        let approvals = AgentPaneRemoteApprovals(machineID: machine, label: "m", restart: { nil }, prepare: { _ in true })
        let keys = KeySeen()
        let started: String = try await AgentRemoteStartCoordinator(approvals: approvals, servesKeyedReason: true, restartsInStart: false)
            .keyedStart(nil, nil, nil, proceed: {}, start: { _, _, _, key in
                await starts.increment(); await keys.see(key?.instance)
                if key != nil { throw AgentRemoteStartRefusal(code: AgentSessionAttachError.needsKeyedStart, machine: machine, keyedRestartSafe: true) }
                return "unkeyed"
            })
        #expect(started == "unkeyed")
        #expect(await starts.read() == (held ? 2 : 1))
        #expect(await keys.seen == (held ? ["run-1", nil] : [nil]))
    }

    private actor KeySeen {
        var seen: [String?] = []
        func see(_ instance: String?) { seen.append(instance) }
    }

    /// The first chat on a machine: its keyed restart binds this app's key, and the retry carries that key (it went unkeyed,
    /// so the chat asked under Full access and only the second one did not). A run that refuses the new key still starts unkeyed.
    @Test(arguments: [true, false])
    func theFirstStartAfterAKeyedRestartCarriesTheNewKey(accepted: Bool) async throws {
        let sent = OSAllocatedUnfairLock<[String]>(initialState: [])
        let machine = "approvals-first-start-\(UUID().uuidString)"
        defer { AcpmuxRemotePersonKeys.shared.drop(machine: machine) }
        let approvals = AgentPaneRemoteApprovals(machineID: machine, label: "m", restart: { nil }, prepare: { _ in
            guard let key = AcpmuxSecretKey() else { return false }
            return AcpmuxRemotePersonKeys.shared.bind(machine: machine, instance: "new-run", key: key, if: { true })
        })
        let started: String = try await AgentRemoteStartCoordinator(approvals: approvals, servesKeyedReason: true)
            .keyedStart(nil, nil, nil, proceed: {}, start: { _, _, _, key in
                let word = key.map { $0.instance ?? "none" } ?? "unkeyed"
                sent.withLock { $0.append(word) }
                if key != nil, !(accepted && key?.instance == "new-run") {
                    throw AgentRemoteStartRefusal(code: AgentSessionAttachError.needsKeyedStart, machine: machine, keyedRestartSafe: true)
                }
                return word
            })
        #expect(started == (accepted ? "new-run" : "unkeyed"))
        #expect(sent.withLock { $0 } == (accepted ? ["none", "new-run"] : ["none", "new-run", "unkeyed"]))
    }

    /// The daemon's word picks the preparation: agents that run there are checked before any handover.
    @Test(arguments: [true, false])
    func aMachineWithRunningAgentsIsPreparedAsSuch(safe: Bool) async throws {
        let asked = OSAllocatedUnfairLock<[AgentPaneRemoteApprovals.Preparation]>(initialState: [])
        let machine = "approvals-running-\(UUID().uuidString)"
        let approvals = AgentPaneRemoteApprovals(machineID: machine, label: "m", restart: { nil }, prepare: { preparation in
            asked.withLock { $0.append(preparation) }
            return false
        })
        let started: String = try await AgentRemoteStartCoordinator(approvals: approvals, servesKeyedReason: true)
            .keyedStart(nil, nil, nil, proceed: {}, start: { _, _, _, key in
                if key != nil { throw AgentRemoteStartRefusal(code: AgentSessionAttachError.needsKeyedStart, machine: machine, keyedRestartSafe: safe) }
                return "unkeyed"
            })
        #expect(started == "unkeyed")
        #expect(asked.withLock { $0 } == [safe ? .daemonSaidSafe : .agentsRunning])
    }

    private actor Prep {
        var ended = false, cancelled = false
        func end(cancelled: Bool) { (ended, self.cancelled) = (true, cancelled) }
    }

    private struct LoginFailed: Error {}

    /// #39069's review: a start whose login threw (an account change) left its approvals prep running past the start's
    /// end, so the start gate was released under a restart. The start owns the prep: cancelled and awaited first.
    @MainActor @Test func aFailedLoginCancelsAndAwaitsThePrepBeforeTheStartEnds() async {
        let prep = Prep()
        await #expect(throws: LoginFailed.self) {
            try await RemoteApprovalPreparations.owned({
                try? await Task.sleep(for: .seconds(30)) // a slow status read; the cancel ends it at once
                await prep.end(cancelled: Task.isCancelled)
                return false
            }) {
                await Task.yield()
                throw LoginFailed()
            }
        }
        #expect(await prep.ended, "the prep ended before the start did")
        #expect(await prep.cancelled, "the prep saw the start's cancel, so it restarts nothing")
    }

    /// A login that passes waits for the prep too, uncancelled: the chat's first start carries the key.
    @MainActor @Test func aPassedLoginAwaitsThePrepUncancelled() async throws {
        let prep = Prep()
        let value = try await RemoteApprovalPreparations.owned({
            await Task.yield()
            await prep.end(cancelled: Task.isCancelled)
            return true
        }) { 7 }
        #expect(value == 7)
        #expect(await prep.ended)
        #expect(await !prep.cancelled)
    }

    /// cmux#54460's overlap: a failed connect cancels and awaits the early prep before the start ends, and runs no later one.
    @MainActor @Test func aFailedConnectCancelsAndAwaitsTheEarlyPrep() async {
        let prep = Prep(), later = Counter()
        await #expect(throws: LoginFailed.self) {
            try await RemoteApprovalPreparations.owned(early: true, connect: { await Task.yield(); throw LoginFailed() }, prepare: { early in
                guard early else { await later.increment(); return true }
                try? await Task.sleep(for: .seconds(30))
                await prep.end(cancelled: Task.isCancelled)
                return false
            }) { 7 }
        }
        #expect(await prep.ended)
        #expect(await prep.cancelled)
        #expect(await later.read() == 0)
    }

    /// The early prep's answer stands, its no too (the status is read once per start); only no early prep runs the later one beside the body.
    @MainActor @Test(arguments: [true, false]) func theEarlyPrepsAnswerStands(earlyAnswer: Bool) async throws {
        let later = Counter(), order = Counter()
        let value = try await RemoteApprovalPreparations.owned(early: true, connect: { await Task.yield() }, prepare: { early in
            if early { await order.increment(); return earlyAnswer }
            await later.increment(); return true
        }) { 7 }
        #expect(value == 7)
        #expect(await order.read() == 1)
        #expect(await later.read() == 0)
        let none = Counter()
        _ = try await RemoteApprovalPreparations.owned(early: false, connect: {}, prepare: { early in #expect(!early); await none.increment(); return true }) { 0 }
        #expect(await none.read() == 1)
    }

    /// cmux#73990: the running daemon's enroll restarts nothing, so a start keys the machine with no status read first.
    @Test func anEnrollKeysWithNoStatusReadAndNoRestart() async {
        let machine = "cloud-approvals-enroll-\(UUID().uuidString)"
        let reads = Counter(), starts = Counter()
        for daemonSaidSafe in [false, true] {
            let prepared = await RemoteApprovalPreparations.shared.prepare(
                machine: machine + "\(daemonSaidSafe)", daemonSaidSafe: daemonSaidSafe, held: false, enroll: { true },
                idle: { await reads.increment(); return true }, restart: { await starts.increment(); return true })
            #expect(prepared)
        }
        #expect(await reads.read() == 0)
        #expect(await starts.read() == 0)
    }

    /// A machine that takes the key only by a restart (the enroll answers nil) is keyed as before: its status, then the restart.
    @Test func aMachineThatNeedsARestartIsKeyedAsBefore() async {
        let machine = "cloud-approvals-needs-restart-\(UUID().uuidString)"
        let reads = Counter(), starts = Counter()
        let prepared = await RemoteApprovalPreparations.shared.prepare(
            machine: machine, daemonSaidSafe: false, held: false, enroll: { nil },
            idle: { await reads.increment(); return true }, restart: { await starts.increment(); return true })
        #expect(prepared)
        #expect(await reads.read() == 1)
        #expect(await starts.read() == 1)
        // An enroll that failed is the answer: no status read, no restart.
        let failed = await RemoteApprovalPreparations.shared.prepare(
            machine: machine + "-failed", daemonSaidSafe: false, held: false, enroll: { false },
            idle: { await reads.increment(); return true }, restart: { await starts.increment(); return true })
        #expect(!failed)
        #expect(await reads.read() == 1)
        #expect(await starts.read() == 1)
    }

    /// A start's enroll beside its connect never restarts and keeps nothing busy, so the try after the connect still runs.
    @Test func anEnrollOnlyPrepNeverRestartsNorKeepsTheMachineBusy() async {
        let machine = "cloud-approvals-enroll-only-\(UUID().uuidString)"
        let reads = Counter(), starts = Counter()
        let early = await RemoteApprovalPreparations.shared.prepare(
            machine: machine, daemonSaidSafe: false, held: false, enroll: { nil }, enrollOnly: true,
            idle: { await reads.increment(); return true }, restart: { await starts.increment(); return true })
        #expect(!early)
        #expect(await reads.read() == 0)
        #expect(await starts.read() == 0)
        let after = await RemoteApprovalPreparations.shared.prepare(
            machine: machine, daemonSaidSafe: false, held: false, enroll: { nil },
            idle: { await reads.increment(); return true }, restart: { await starts.increment(); return true })
        #expect(after)
        #expect(await starts.read() == 1)
    }

    /// `again`: a refused early enroll (a machine whose daemon was not up yet) is tried once more beside the body; a yes is not.
    @MainActor @Test(arguments: [true, false]) func aRefusedEarlyEnrollIsTriedAgainAfterTheConnect(earlyAnswer: Bool) async throws {
        let later = Counter()
        let value = try await RemoteApprovalPreparations.owned(early: true, again: true, connect: { await Task.yield() }, prepare: { early in
            if early { return earlyAnswer }
            await later.increment(); return true
        }) { 7 }
        #expect(value == 7)
        #expect(await later.read() == (earlyAnswer ? 0 : 1))
    }
}
