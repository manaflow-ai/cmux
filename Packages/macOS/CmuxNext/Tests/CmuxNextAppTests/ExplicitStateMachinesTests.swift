import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDaemon
@testable import CmuxNextDaemonService
import CmuxNextFocus
@testable import CmuxNextFocusUI
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Foundation
import Observation
import os
import Testing

/// Regression and invariant tests for the explicit state machines (Track G):
/// phase labels (`CustomStringConvertible`), impossible-state prevention,
/// teardown absorption, `@Observable` granularity, and `CreationInputBuffer.cancel(tab:)`
/// atomic map hygiene.
@MainActor @Suite(.serialized, .closesItsWindows)
struct ExplicitStateMachinesTests {
    // MARK: - FocusCoordinator.DrainPhase

    private final class PhaseRecordingApplier: FocusEffectApplying {
        weak var coordinator: FocusCoordinator?
        var observedPhases: [FocusCoordinator.DrainPhase] = []
        var observedFlags: [(running: Bool, applying: Bool, omnibar: Bool)] = []

        func apply(_ effects: [FocusEffect], state: FocusState) {
            guard let coordinator else { return }
            observedPhases.append(coordinator.drainPhase)
            observedFlags.append((coordinator.isRunning, coordinator.isApplying, coordinator.isReturningToOmnibar))
            coordinator.responderDidChange(.content(pane: "a"), source: .programmatic)
        }
    }

    @Test func focusDrainPhaseLabelsAndTransitions() {
        typealias Phase = FocusCoordinator.DrainPhase
        let cases: [(Phase, String)] = [
            (.idle, "idle"),
            (.reducing, "reducing"),
            (.applying(returningToOmnibar: false), "applying"),
            (.applying(returningToOmnibar: true), "applying.omnibar_return"),
        ]
        for (phase, expected) in cases {
            #expect(phase.phaseLabel == expected)
            #expect(String(describing: phase) == expected)
        }

        // Legal transitions.
        #expect(Phase.idle.canTransition(to: .reducing))
        #expect(Phase.reducing.canTransition(to: .applying(returningToOmnibar: false)))
        #expect(Phase.reducing.canTransition(to: .applying(returningToOmnibar: true)))
        #expect(Phase.applying(returningToOmnibar: false).canTransition(to: .reducing))
        #expect(Phase.applying(returningToOmnibar: true).canTransition(to: .reducing))
        #expect(Phase.reducing.canTransition(to: .idle))

        // Impossible transitions rejected.
        #expect(!Phase.idle.canTransition(to: .idle))
        #expect(!Phase.idle.canTransition(to: .applying(returningToOmnibar: false)))
        #expect(!Phase.idle.canTransition(to: .applying(returningToOmnibar: true)))
        #expect(!Phase.reducing.canTransition(to: .reducing))
        #expect(!Phase.applying(returningToOmnibar: false).canTransition(to: .idle))
        #expect(!Phase.applying(returningToOmnibar: true).canTransition(to: .idle))
        #expect(!Phase.applying(returningToOmnibar: false).canTransition(to: .applying(returningToOmnibar: true)))
    }

    @Test func focusCoordinatorDrainsThroughExplicitPhasesAndSuppressesEchoes() {
        let focus = FocusCoordinator(machine: FocusMachine())
        let applier = PhaseRecordingApplier()
        applier.coordinator = focus
        focus.applier = applier

        var sawReducingInObserver = false
        var sawSuppressed = false
        focus.observer = { note in
            switch note {
            case .reduced:
                if focus.drainPhase == .reducing, focus.isRunning, !focus.isApplying, !focus.isReturningToOmnibar {
                    sawReducingInObserver = true
                }
            case .suppressedResponder:
                sawSuppressed = true
            case .refusedByRun:
                break
            }
        }

        #expect(focus.drainPhase == .idle)
        #expect(!focus.isRunning && !focus.isApplying && !focus.isReturningToOmnibar)

        let topology = FocusTopology(workspace: "w", panes: [
            .init(id: "a", tabs: [.init(id: "t-a", kind: .terminal)], selected: "t-a"),
            .init(id: "b", tabs: [.init(id: "t-b", kind: .terminal)], selected: "t-b"),
        ])
        focus.send(.topology(topology))
        focus.send(.focusPane("b", source: .programmatic))

        #expect(sawReducingInObserver)
        #expect(applier.observedPhases.contains(.applying(returningToOmnibar: false)))
        #expect(applier.observedFlags.allSatisfy { $0.running && $0.applying })
        #expect(sawSuppressed)
        #expect(focus.drainPhase == .idle)
        #expect(!focus.isRunning && !focus.isApplying && !focus.isReturningToOmnibar)
    }

    // MARK: - WindowOverlayLayer.Phase & PageUpdateNeed

    @Test func overlayPageUpdateNeedMergeIsMonotonicAndPreservesForced() {
        typealias Need = WindowOverlayLayer.PageUpdateNeed
        let table: [(Need, Need, Need)] = [
            (.none, .none, .none),
            (.none, .normal, .normal),
            (.none, .forced, .forced),
            (.normal, .none, .normal),
            (.normal, .normal, .normal),
            (.normal, .forced, .forced),
            (.forced, .none, .forced),
            (.forced, .normal, .forced),
            (.forced, .forced, .forced),
        ]
        for (lhs, rhs, expected) in table {
            var value = lhs
            value.merge(rhs)
            #expect(value == expected, "merge(\(lhs), \(rhs)) -> \(value), expected \(expected)")
        }
    }

    @Test func overlayPhaseLabelsNestingAndTeardownAbsorption() {
        typealias Phase = WindowOverlayLayer.Phase
        typealias Dirty = WindowOverlayLayer.LayoutDirty
        #expect(Phase.idle.phaseLabel == "idle")
        #expect(String(describing: Phase.inLayout(depth: 2, dirty: Dirty(), evaluating: false)) == "inLayout(2)")
        #expect(Phase.inLayout(depth: 1, dirty: Dirty(), evaluating: true).phaseLabel == "inLayout(1).evaluating")
        #expect(Phase.evaluating.phaseLabel == "evaluating")
        #expect(Phase.tornDown.phaseLabel == "tornDown")

        var phase: Phase = .idle
        phase.beginLayout(initialPageUpdate: .normal)
        #expect(phase == .inLayout(depth: 1, dirty: Dirty(pageUpdate: .normal), evaluating: false))
        let evalDuringLayout = phase.beginEvaluating()
        #expect(!evalDuringLayout)

        phase.beginLayout(initialPageUpdate: .forced)
        #expect(phase.phaseLabel == "inLayout(2)")
        #expect(phase == .inLayout(depth: 2, dirty: Dirty(pageUpdate: .forced), evaluating: false))
        let recordedFirst = phase.recordInLayout {
            $0.rectsChanged = true
            $0.evaluate = true
            $0.geometry = true
            $0.pageUpdate.merge(.normal)
        }
        #expect(recordedFirst)
        let recordedSecond = phase.recordInLayout { $0.pageUpdate.merge(.normal) }
        #expect(recordedSecond)
        let nestedEnd = phase.endLayout()
        #expect(nestedEnd == nil)
        let flushed = phase.endLayout()
        #expect(flushed == Dirty(pageUpdate: .forced, rectsChanged: true, evaluate: true, geometry: true))
        #expect(phase == .idle)

        // Exception-recovery reset clears stuck depth and returns pending dirty flags.
        phase.beginLayout()
        phase.beginLayout()
        let recordedReset = phase.recordInLayout { $0.evaluate = true }
        #expect(recordedReset)
        let resetDirty = phase.resetLayout()
        #expect(resetDirty == Dirty(evaluate: true))
        #expect(phase == .idle)

        // Evaluation stays orthogonal to layout nesting and blocks reentrancy.
        let startedEval = phase.beginEvaluating()
        #expect(startedEval)
        #expect(phase.isEvaluating)
        let reenteredEval = phase.beginEvaluating()
        #expect(!reenteredEval)
        phase.beginLayout(initialPageUpdate: .normal)
        #expect(phase == .inLayout(depth: 1, dirty: Dirty(pageUpdate: .normal), evaluating: true))
        #expect(phase.isEvaluating && phase.layoutDepth == 1)
        phase.beginLayout(initialPageUpdate: .forced)
        #expect(phase == .inLayout(depth: 2, dirty: Dirty(pageUpdate: .forced), evaluating: true))
        let evalInnerEnd = phase.endLayout()
        #expect(evalInnerEnd == nil && phase.isEvaluating && phase.layoutDepth == 1)
        let evalOuterEnd = phase.endLayout()
        #expect(evalOuterEnd == Dirty(pageUpdate: .forced))
        #expect(phase == .evaluating && phase.isEvaluating && phase.layoutDepth == 0)

        // resetLayout() while evaluating restores `.evaluating`.
        phase.beginLayout()
        let recordedEvalReset = phase.recordInLayout { $0.rectsChanged = true }
        #expect(recordedEvalReset)
        let evalResetDirty = phase.resetLayout()
        #expect(evalResetDirty == Dirty(rectsChanged: true))
        #expect(phase == .evaluating && phase.isEvaluating)

        // endEvaluating() during a nested layout clears `evaluating` without dropping depth or dirty flags.
        phase.beginLayout(initialPageUpdate: .normal)
        phase.endEvaluating()
        #expect(phase == .inLayout(depth: 1, dirty: Dirty(pageUpdate: .normal), evaluating: false))
        #expect(!phase.isEvaluating && phase.layoutDepth == 1)
        let postEvalEnd = phase.endLayout()
        #expect(postEvalEnd == Dirty(pageUpdate: .normal) && phase == .idle)

        // Tearing down mid-evaluation is never reverted by endEvaluating().
        let startedForTeardown = phase.beginEvaluating()
        #expect(startedForTeardown)
        phase.tearDown()
        phase.endEvaluating()
        #expect(phase == .tornDown && !phase.isEvaluating)

        // `.tornDown` absorbs every subsequent mutation.
        phase.beginLayout(initialPageUpdate: .forced)
        #expect(phase == .tornDown)
        let recordedAfterTeardown = phase.recordInLayout { $0.rectsChanged = true; $0.pageUpdate.merge(.forced) }
        #expect(!recordedAfterTeardown)
        let endAfterTeardown = phase.endLayout()
        #expect(endAfterTeardown == nil)
        let resetAfterTeardown = phase.resetLayout()
        #expect(resetAfterTeardown == nil)
        let evalAfterTeardown = phase.beginEvaluating()
        #expect(!evalAfterTeardown)
        phase.endEvaluating()
        #expect(phase == .tornDown)
    }

    @Test func overlayLayerInstanceIgnoresMutationsAfterTeardown() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 320, height: 240),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let layer = WindowOverlayLayer(window: window)
        defer { layer.teardown(); window.close() }

        #expect(layer.phase == .idle && layer.layoutDepth == 0 && !layer.isTornDown && !layer.isEvaluating)
        layer.windowWillLayout()
        #expect(layer.layoutDepth == 1)
        layer.interactiveRectsDidChange(shapesChanged: true)
        layer.evaluate()
        if case .inLayout(let depth, let dirty, let evaluating) = layer.phase {
            #expect(depth == 1 && !evaluating && dirty.rectsChanged && dirty.evaluate && dirty.pageUpdate == .normal)
        } else {
            Issue.record("expected .inLayout, got \(layer.phase)")
        }
        layer.windowDidLayout()
        #expect(layer.phase == .idle && layer.layoutDepth == 0)

        layer.teardown()
        #expect(layer.isTornDown && layer.phase == .tornDown)
        layer.windowWillLayout()
        layer.interactiveRectsDidChange(shapesChanged: true)
        layer.evaluate()
        layer.windowDidLayout()
        #expect(layer.phase == .tornDown && layer.layoutDepth == 0 && !layer.isEvaluating)
    }

    // MARK: - WindowManager.RestorePhase

    @Test func windowManagerRestorePhaseLabelsAndTransitions() {
        typealias Phase = WindowManager.RestorePhase
        let labels: [(Phase, String)] = [
            (.waitingLaunch, "waitingLaunch"),
            (.restoring(.reading), "restoring.reading"),
            (.restoring(.applying), "restoring.applying"),
            (.restoring(.givingUp), "restoring.giving_up"),
            (.restored(recordsInstalled: true), "restored"),
            (.restored(recordsInstalled: false), "restored.unread"),
            (.gaveUp, "gaveUp"),
        ]
        for (phase, expected) in labels {
            #expect(phase.phaseLabel == expected)
            #expect(String(describing: phase) == expected)
        }

        // Legal sequence.
        #expect(Phase.waitingLaunch.canTransition(to: .restoring(.reading)))
        #expect(Phase.restoring(.reading).canTransition(to: .waitingLaunch))
        #expect(Phase.restoring(.reading).canTransition(to: .restoring(.givingUp)))
        #expect(Phase.restoring(.givingUp).canTransition(to: .gaveUp))
        #expect(Phase.gaveUp.canTransition(to: .restoring(.reading)))
        #expect(Phase.restoring(.reading).canTransition(to: .restoring(.applying)))
        #expect(Phase.restoring(.applying).canTransition(to: .restored(recordsInstalled: true)))
        #expect(Phase.restoring(.applying).canTransition(to: .restored(recordsInstalled: false)))
        #expect(Phase.restored(recordsInstalled: true).canTransition(to: .restored(recordsInstalled: false)))

        // Impossible jumps rejected.
        #expect(!Phase.waitingLaunch.canTransition(to: .restored(recordsInstalled: true)))
        #expect(!Phase.waitingLaunch.canTransition(to: .gaveUp))
        #expect(!Phase.waitingLaunch.canTransition(to: .restoring(.applying)))
        #expect(!Phase.gaveUp.canTransition(to: .restored(recordsInstalled: true)))
        #expect(!Phase.restoring(.givingUp).canTransition(to: .restored(recordsInstalled: true)))
        #expect(!Phase.restored(recordsInstalled: true).canTransition(to: .waitingLaunch))
        #expect(!Phase.restored(recordsInstalled: false).canTransition(to: .restored(recordsInstalled: true)))

        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        #expect(services.windows.restorePhase == .waitingLaunch)
        #expect(!services.windows.maySaveWindows)
        #expect(services.windows.savedWindowsUnread)
        #expect(!services.windows.restored && !services.windows.restoring && !services.windows.restoreGaveUp)
    }

    // MARK: - SidebarDocStore.DocPhase & LoadPhase

    private static let sidebarDocument = Data(#"""
    {"revision":"1","sections":[{"id":"sec_pinned","kind":{"type":"pinned"}},
                                {"id":"sec_m_s1","kind":{"type":"machine","session_id":"s1"}}],
     "items":[{"id":"itm_1","section":"sec_pinned","order":"a",
               "body":{"type":"workspace","ref":{"session_id":"s1","workspace_id":"ws-1"}}}]}
    """#.utf8)

    private final class GatedSidebarRemote: SidebarDocRemote {
        var isAvailable = true
        var calls = 0
        private var waiters: [CheckedContinuation<Data, any Error>] = []
        private var callWaiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []

        func get() async throws -> Data {
            calls += 1
            let ready = callWaiters.filter { $0.target <= calls }
            callWaiters.removeAll { $0.target <= calls }
            for entry in ready { entry.continuation.resume() }
            return try await withCheckedThrowingContinuation { waiters.append($0) }
        }
        func waitForCall(_ count: Int) async {
            guard calls < count else { return }
            await withCheckedContinuation { callWaiters.append((count, $0)) }
        }
        func resumeNext() {
            guard !waiters.isEmpty else { return }
            waiters.removeFirst().resume(returning: ExplicitStateMachinesTests.sidebarDocument)
        }
        func move(_ items: [String], to target: SidebarDocTarget, key: String) async throws -> SidebarDocReply { throw CancellationError() }
        func pin(_ items: [String], key: String) async throws -> SidebarDocReply { throw CancellationError() }
        func unpin(_ items: [String], key: String) async throws -> SidebarDocReply { throw CancellationError() }
        func adopt(_ refs: [SidebarDocWorkspaceRef], key: String) async throws -> SidebarDocReply { throw CancellationError() }
        func apply(ops: Data, key: String) async throws -> SidebarDocReply { throw CancellationError() }
    }

    @Test func sidebarDocStorePhasesAndObservationGranularity() async throws {
        let emptyProjection = SidebarDocProjection(rows: [], records: SidebarDocRecords(), revision: 1)
        let docLabels: [(SidebarDocStore.DocPhase, String)] = [
            (.inactive, "inactive"),
            (.provisional(nil), "provisional.pending"),
            (.provisional(emptyProjection), "provisional"),
            (.live(nil), "live.pending"),
            (.live(emptyProjection), "live"),
        ]
        for (phase, expected) in docLabels {
            #expect(phase.phaseLabel == expected)
            #expect(String(describing: phase) == expected)
            // Invariants: inactive never holds `shown`; provisional is always active.
            if !phase.isActive { #expect(phase.shown == nil && !phase.isProvisional) }
            if phase.isProvisional { #expect(phase.isActive) }
        }

        let loadLabels: [(SidebarDocStore.LoadPhase, String)] = [
            (.idle, "idle"),
            (.loading(refetchQueued: false), "loading"),
            (.loading(refetchQueued: true), "loading.refetch_queued"),
        ]
        for (phase, expected) in loadLabels {
            #expect(phase.phaseLabel == expected)
            #expect(String(describing: phase) == expected)
            if phase.refetchQueued { #expect(phase.isLoading) }
        }

        let store = SidebarDocStore(remote: nil)
        #expect(store.docPhase == .inactive && store.loadPhase == .idle)
        #expect(store.loadProvisional(Self.sidebarDocument))
        #expect(store.docPhase == .provisional(nil) && store.isActive && store.isProvisional && store.shown == nil)

        // Updating `shown` inside `.provisional` must NOT spuriously invalidate `isActive` observers.
        let activeInvalidated = OSAllocatedUnfairLock(initialState: false)
        let shownInvalidated = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = store.isActive } onChange: { activeInvalidated.withLock { $0 = true } }
        withObservationTracking { _ = store.shown } onChange: { shownInvalidated.withLock { $0 = true } }
        store.show(live: [SidebarDocWorkspaceRef(sessionID: "s1", workspaceID: "ws-1")])
        #expect(!activeInvalidated.withLock { $0 }, "updating `shown` while already active must not invalidate `isActive`")
        #expect(shownInvalidated.withLock { $0 })
        #expect(store.docPhase.phaseLabel == "provisional" && store.shown != nil)

        store.dropProvisional()
        #expect(store.docPhase == .inactive && !store.isActive && !store.isProvisional && store.shown == nil)

        // Test-only direct `shown` assignment promotes `.inactive` to `.live` so `!isActive && shown != nil` stays impossible.
        store.shown = emptyProjection
        #expect(store.docPhase == .live(emptyProjection) && store.isActive && !store.isProvisional)

        // `LoadPhase` queues a refetch strictly while `.loading`.
        let remote = GatedSidebarRemote()
        let asyncStore = SidebarDocStore(remote: remote)
        asyncStore.refresh()
        #expect(asyncStore.loadPhase == .loading(refetchQueued: false) && asyncStore.loading)
        asyncStore.refresh()
        #expect(asyncStore.loadPhase == .loading(refetchQueued: true))
        await remote.waitForCall(1)
        remote.resumeNext()
        await remote.waitForCall(2)
        #expect(asyncStore.loadPhase == .loading(refetchQueued: false))
        remote.resumeNext()
        await asyncStore.settled()
        #expect(asyncStore.loadPhase == .idle && !asyncStore.loading)
        #expect(asyncStore.docPhase == .live(nil) && asyncStore.isActive && !asyncStore.isProvisional)
    }

    // MARK: - DaemonRecovery.Phase

    @Test func daemonRecoveryPhaseLabelsPrecedenceAndIsRestoringGranularity() {
        let now = Date(timeIntervalSinceReferenceDate: 1_000_000)
        let report1 = RestoreProgressReport(session: "s", pid: 7, waitedMs: 1_000, updatedAt: now)
        let report2 = RestoreProgressReport(session: "s", pid: 7, waitedMs: 6_000, updatedAt: now.addingTimeInterval(5))
        let transient = DaemonStartFailure(kind: .failed, detail: "retry")
        let diskFull = DaemonStartFailure(kind: .diskFull, detail: "no space")

        let labels: [(DaemonRecovery.Phase, String)] = [
            (.healthy, "healthy"),
            (.restoring(report1), "restoring"),
            (.startFailing(transient, persistent: false), "startFailing.transient"),
            (.startFailing(diskFull, persistent: true), "startFailing.persistent"),
            (.unresponsive, "unresponsive"),
            (.restarting, "restarting"),
            (.restartFailed(reason: "err", requested: false), "restartFailed.automatic"),
            (.restartFailed(reason: "err", requested: true), "restartFailed.requested"),
        ]
        for (phase, expected) in labels {
            #expect(phase.phaseLabel == expected)
            #expect(String(describing: phase) == expected)
        }

        let recovery = DaemonRecovery()
        #expect(recovery.phase == .healthy && !recovery.offersRestart && !recovery.isRestoring && !recovery.isRestarting)

        recovery.noteDaemonAnswering(false)
        #expect(recovery.phase == .unresponsive && recovery.daemonNotAnswering)

        recovery.noteStart(transient, failedInARow: 1)
        #expect(recovery.phase == .startFailing(transient, persistent: false) && !recovery.startFailurePersists)

        recovery.noteStart(diskFull, failedInARow: 1)
        #expect(recovery.phase == .startFailing(diskFull, persistent: true) && recovery.startFailurePersists)

        recovery.noteRestoring(report1)
        #expect(recovery.phase == .restoring(report1) && recovery.isRestoring && recovery.startFailure == diskFull)

        // Progress tick updates `restoring` and `phase` without invalidating `isRestoring` observers.
        let isRestoringFired = OSAllocatedUnfairLock(initialState: false)
        let restoringFired = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = recovery.isRestoring } onChange: { isRestoringFired.withLock { $0 = true } }
        withObservationTracking { _ = recovery.restoring } onChange: { restoringFired.withLock { $0 = true } }
        recovery.noteRestoring(report2)
        #expect(!isRestoringFired.withLock { $0 }, "progress line must not invalidate `isRestoring`")
        #expect(restoringFired.withLock { $0 } && recovery.restoring?.waitedMs == 6_000)

        recovery.noteRestoring(nil)
        #expect(!recovery.isRestoring && recovery.restoring == nil)
        #expect(recovery.phase == .startFailing(diskFull, persistent: true))

        recovery.noteStart(nil, failedInARow: 0)
        #expect(recovery.startFailure == nil && !recovery.startFailurePersists)
        #expect(recovery.phase == .unresponsive)

        recovery.noteDaemonAnswering(true)
        #expect(recovery.phase == .healthy && !recovery.daemonNotAnswering)
    }

    // MARK: - CreationInputBuffer.cancel(tab:) & TicketPhase

    private static func keyEvent(_ chars: String, code: UInt16) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                      context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code))
    }

    @Test func creationInputBufferCancelTabPurgesWorkspaceTicketsAndPressLanes() throws {
        let phaseLabels: [(CreationInputBuffer.TicketPhase, String)] = [
            (.pending, "pending"),
            (.closing, "closing"),
            (.answeringClose, "answeringClose"),
            (.resolved, "resolved"),
            (.failed, "failed"),
            (.stranded, "stranded"),
            (.absent, "absent"),
        ]
        for (phase, expected) in phaseLabels {
            #expect(phase.phaseLabel == expected)
            #expect(String(describing: phase) == expected)
        }

        let buffer = CreationInputBuffer(began: .now)
        let origin = CreationInputBuffer.HeldLane(tab: "origin-tab", machine: "local")
        let cancelled = buffer.open(generation: 1, earlyTab: "prov-ws", tab: "prov-ws", machine: "local",
                                    newWorkspace: true, newTerminal: true, standInSends: false,
                                    pressTerminal: origin, personMoves: 7)
        buffer.capture(try Self.keyEvent("x", code: 7), focusedTab: "prov-ws", forNewWorkspace: true)
        #expect(buffer.ticketPhase(cancelled) == .pending)
        #expect(buffer.hasTrackedState(for: cancelled))

        #expect(buffer.cancel(tab: "prov-ws"))
        #expect(!buffer.cancel(tab: "prov-ws"))
        #expect(!buffer.hasTrackedState(for: cancelled), "cancel(tab:) leaked per-ticket map entries (e.g. workspaceTickets / pressLanes)")
        #expect(buffer.ticketPhase(cancelled) == .absent)
        #expect(!buffer.dropKeys(ofWorkspacesOtherThan: "other"), "cancelled workspace ticket leaked in workspaceTickets")
        #expect(buffer.awaitedWorkspace == nil && buffer.shownWorkspaceToWaitFor == nil)

        // With `workspaceTickets` clean, `personMovedOn()` does not clobber a newer non-workspace creation's generation,
        // and `bindNewWorkspaceKeys` does not resurrect a cancelled ticket's lane.
        let keeper = buffer.open(generation: 9, tab: "keeper-tab")
        buffer.personMovedOn()
        #expect(buffer.newestGeneration == 9)
        buffer.bindNewWorkspaceKeys(to: "some-tab", machine: "local")
        #expect(!buffer.hasTrackedState(for: cancelled))
        #expect(buffer.ticketPhase(keeper) == .pending)
    }

    @Test func creationInputBufferCancelTabPreservesSiblingWorkspaceTicketAndPhases() throws {
        let buffer = CreationInputBuffer(began: .now)
        let pressA = CreationInputBuffer.HeldLane(tab: "press-a", machine: nil)
        let pressB = CreationInputBuffer.HeldLane(tab: "press-b", machine: nil)
        let ticketA = buffer.open(generation: 1, tab: "ws-a", newWorkspace: true, pressTerminal: pressA, personMoves: 3)
        let ticketB = buffer.open(generation: 2, tab: "ws-b", newWorkspace: true, pressTerminal: pressB, personMoves: 3)
        buffer.capture(try Self.keyEvent("a", code: 0), focusedTab: "ws-a", forNewWorkspace: true)
        let keyB = try Self.keyEvent("b", code: 11)
        buffer.capture(keyB, focusedTab: "ws-b", forNewWorkspace: true)

        #expect(buffer.cancel(tab: "ws-a"))
        #expect(!buffer.hasTrackedState(for: ticketA))
        #expect(buffer.hasTrackedState(for: ticketB) && buffer.ticketPhase(ticketB) == .pending)

        buffer.endReplyWait(personMoves: 3, shows: { $0 == "press-b" })
        let delivered = buffer.take(focused: nil) { _, _ in false }
        #expect(delivered.count == 1)
        #expect(delivered.first?.lane == pressB)

        // Close and failure phases.
        let closeTicket = buffer.openClose(closing: ["c1"], machine: nil)
        #expect(buffer.ticketPhase(closeTicket) == .closing)
        buffer.parkClose(closeTicket)
        #expect(buffer.ticketPhase(closeTicket) == .answeringClose)

        let failedWS = buffer.open(generation: 4, newWorkspace: true, pressTerminal: pressA, personMoves: 3)
        buffer.resolve(failedWS, awaitsFocus: false)
        #expect(buffer.ticketPhase(failedWS) == .failed)

        let strandedWS = buffer.open(generation: 5, newWorkspace: true, pressTerminal: pressA, personMoves: 3)
        buffer.endReplyWait(personMoves: 99, shows: { _ in true })
        #expect(buffer.ticketPhase(strandedWS) == .stranded)
    }

    @Test func creationInputBufferAwaitSurfaceClearsAwaitsPage() {
        let buffer = CreationInputBuffer(began: .now)
        let ticket = buffer.open(generation: 1, newWorkspace: true)
        buffer.personMovedOn()
        buffer.resolve(ticket, awaitsFocus: true)

        buffer.awaitContent(AwaitedContent(tab: "page-1", kind: .browser), machine: nil)
        #expect(buffer.awaitedTab == "page-1" && buffer.awaitsPage)
        #expect(!buffer.passesOn(focusedTab: "other"))

        buffer.awaitSurface(of: CreationInputBuffer.HeldLane(tab: "term-1", machine: "local"))
        #expect(buffer.awaitedTab == "term-1" && !buffer.awaitsPage)
        #expect(buffer.passesOn(focusedTab: "other"))
        #expect(!buffer.passesOn(focusedTab: "term-1"))
    }
}
