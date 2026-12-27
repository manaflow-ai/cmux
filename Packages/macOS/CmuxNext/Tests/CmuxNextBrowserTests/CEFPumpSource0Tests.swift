@testable import CmuxNextBrowser
import CmuxNextCompat
import CmuxNextWakeups
import CoreFoundation
import Foundation
import Testing

/// Verifies that `CEFRunLoopPumpTimer` + `CEFMessagePump` drive immediate (`delay <= 0`) work
/// through a `CFRunLoopSource0` instead of `CFRunLoopPerformBlock` + `CFRunLoopTimer(now + 0)`:
/// - Zero `CFRunLoopTimerSetNextFireDate` calls on immediate requests (main-thread or cross-thread).
/// - Runs in `__CFRunLoopDoSources0`, before `BeforeWaiting` (Core Animation commit) in the same
///   run-loop turn, matching Chromium's `MessagePumpCFRunLoopBase`.
/// - Preserves re-entrancy, `runIfDue()` deduplication, delayed timer arming, and clean `stop()`.
@MainActor
@Suite struct CEFPumpSource0Tests {
    @Test func immediateWorkUsesSource0WithZeroTimerSyscalls() {
        let timer = CEFRunLoopPumpTimer()
        let ledger = WakeupLedger()
        let gate = CEFPumpCrossThreadGate(ledger: ledger)
        var runs = 0
        let pump = CEFMessagePump(work: { runs += 1 }, safetyNet: .none, timer: timer, ledger: ledger, gate: gate)
        pump.start()
        defer { pump.stop() }

        while runs < 1 {
            CFRunLoopRunInMode(.defaultMode, 0.05, true)
        }
        for i in 1...100 {
            pump.request(milliseconds: 0)
            let deadline = CFAbsoluteTimeGetCurrent() + 0.5
            while runs < i + 1 && CFAbsoluteTimeGetCurrent() < deadline {
                CFRunLoopRunInMode(.defaultMode, 0.01, true)
            }
        }
        #expect(runs == 101)
        #expect(timer.timerArmCalls == 0, "immediate requests must not arm CFRunLoopTimer")
        #expect(timer.timerDisarmCalls == 0, "disarming an already-parked timer must not call CFRunLoopTimerSetNextFireDate")
        #expect(timer.sourceSignalCalls >= 101)
    }

    @Test func crossThreadImmediateRunsBeforeBeforeWaitingCommitInSameTurn() {
        let timer = CEFRunLoopPumpTimer()
        let ledger = WakeupLedger()
        let gate = CEFPumpCrossThreadGate(ledger: ledger)
        let armed = Atomic<Bool>(false)
        var events: [String] = []
        let pump = CEFMessagePump(work: {
            if armed.load(ordering: .relaxed) {
                events.append("work")
            }
        }, safetyNet: .none, timer: timer, ledger: ledger, gate: gate)
        pump.start()
        defer { pump.stop() }

        // Drain startup pass before observing.
        CFRunLoopRunInMode(.defaultMode, 0.05, true)

        // Observe BeforeWaiting at Core Animation's commit order (2_000_000).
        let observer = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault, CFRunLoopActivity.beforeWaiting.rawValue, true, 2_000_000
        ) { _, _ in
            MainActor.assumeIsolated {
                if armed.load(ordering: .relaxed) {
                    events.append("beforeWaiting")
                }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        defer { CFRunLoopObserverInvalidate(observer) }

        // Signal immediate work from a background thread while the main run loop is active.
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + .microseconds(500)) {
            armed.store(true, ordering: .relaxed)
            let signaled = gate.signalImmediate()
            precondition(signaled, "expected attached immediate source")
        }

        let deadline = CFAbsoluteTimeGetCurrent() + 0.5
        while !events.contains("work") && CFAbsoluteTimeGetCurrent() < deadline {
            CFRunLoopRunInMode(.defaultMode, 0.05, false)
        }
        let firstWork = events.firstIndex(of: "work")
        let firstCommit = events.firstIndex(of: "beforeWaiting")
        #expect(firstWork != nil, "cross-thread immediate signal did not run work: \(events)")
        if let firstWork, let firstCommit {
            #expect(firstWork < firstCommit, "work must run before BeforeWaiting (CA commit) in the same turn, got: \(events)")
        }
        #expect(timer.timerArmCalls == 0)
        #expect(pump.stats.immediateRequests >= 1)
    }

    @Test func runIfDueDrainsCrossThreadImmediateWithoutDoubleFire() {
        let timer = CEFRunLoopPumpTimer()
        let ledger = WakeupLedger()
        let gate = CEFPumpCrossThreadGate(ledger: ledger)
        var runs = 0
        let pump = CEFMessagePump(work: { runs += 1 }, safetyNet: .none, timer: timer, ledger: ledger, gate: gate)
        pump.start()
        defer { pump.stop() }

        while runs < 1 {
            CFRunLoopRunInMode(.defaultMode, 0.05, true)
        }
        #expect(gate.signalImmediate() == true)
        #expect(gate.immediatePending == true)

        // Draining synchronously via runIfDue must run once; the already-signaled source0 must then no-op.
        pump.runIfDue()
        #expect(runs == 2)
        #expect(gate.immediatePending == false)

        CFRunLoopRunInMode(.defaultMode, 0.02, true)
        #expect(runs == 2, "source0 firing after runIfDue already drained work must not double-run")
    }

    @Test func reentrantImmediateWorkDuringWorkSchedulesNextSource0Pass() {
        let timer = CEFRunLoopPumpTimer()
        let ledger = WakeupLedger()
        let gate = CEFPumpCrossThreadGate(ledger: ledger)
        var runs = 0
        var pump: CEFMessagePump!
        pump = CEFMessagePump(work: {
            runs += 1
            if runs < 5 {
                pump.request(milliseconds: 0)
            }
        }, safetyNet: .none, timer: timer, ledger: ledger, gate: gate)
        pump.start()
        defer { pump.stop() }

        let deadline = CFAbsoluteTimeGetCurrent() + 0.5
        while runs < 5 && CFAbsoluteTimeGetCurrent() < deadline {
            CFRunLoopRunInMode(.defaultMode, 0.01, true)
        }
        #expect(runs == 5)
        #expect(timer.timerArmCalls == 0)
        #expect(timer.timerDisarmCalls == 0)
    }

    /// The repeating timer moves its own next fire to `parkedInterval` away as it fires, so a delayed pass costs the
    /// one arm and no disarm (`CEFRunLoopPumpTimer`).
    @Test func delayedWorkArmsTheTimerOnceAndItParksItself() {
        let timer = CEFRunLoopPumpTimer()
        let ledger = WakeupLedger()
        let gate = CEFPumpCrossThreadGate(ledger: ledger)
        var runs = 0
        let pump = CEFMessagePump(work: { runs += 1 }, safetyNet: .none, timer: timer, ledger: ledger, gate: gate)
        pump.start()
        defer { pump.stop() }

        while runs < 1 {
            CFRunLoopRunInMode(.defaultMode, 0.05, true)
        }
        pump.request(milliseconds: 15)
        #expect(timer.timerArmCalls == 1)

        let deadline = CFAbsoluteTimeGetCurrent() + 0.5
        while runs < 2 && CFAbsoluteTimeGetCurrent() < deadline {
            CFRunLoopRunInMode(.defaultMode, 0.01, false)
        }
        #expect(runs == 2)
        #expect(timer.timerArmCalls == 1)
        #expect(timer.timerDisarmCalls == 0)
        // Parked: no pass runs until the next request.
        CFRunLoopRunInMode(.defaultMode, 0.05, false)
        #expect(runs == 2)
    }

    @Test func stopDetachesImmediateSourceAndSuppressesFurtherSignals() {
        let timer = CEFRunLoopPumpTimer()
        let ledger = WakeupLedger()
        let gate = CEFPumpCrossThreadGate(ledger: ledger)
        var runs = 0
        let pump = CEFMessagePump(work: { runs += 1 }, safetyNet: .none, timer: timer, ledger: ledger, gate: gate)
        pump.start()
        while runs < 1 {
            CFRunLoopRunInMode(.defaultMode, 0.05, true)
        }
        pump.stop()
        #expect(gate.signalImmediate() == false)
        CFRunLoopRunInMode(.defaultMode, 0.02, true)
        #expect(runs == 1)
    }

    /// Same-harness BEFORE vs AFTER benchmark comparing cross-thread immediate wakeup delivery:
    /// - BEFORE (legacy): `CFRunLoopPerformBlock` -> `CFRunLoopTimerSetNextFireDate(now + 0)` + `disarm`
    /// - AFTER (this PR): `CEFPumpCrossThreadGate.signalImmediate()` -> `CFRunLoopSource0`
    /// Measures pre-`BeforeWaiting` (pre-Core Animation commit) hit rate, timer syscalls, and wakeup-to-work latency.
    @Test func benchmarkBeforeVsAfterImmediateDelivery() {
        let rounds = 60

        // --- BEFORE: legacy CFRunLoopPerformBlock + CFRunLoopTimer(now + 0) ---
        var beforeBeforeCommit = 0
        var beforeAfterCommit = 0
        var beforeTimerSyscalls = 0
        var beforeLatenciesUs: [Double] = []
        let legacySignaledAt = Atomic<UInt64>(0)
        var sawCommitAfterSignal = false
        var legacyCompleted = 0
        var legacyTimer: CFRunLoopTimer?
        legacyTimer = CFRunLoopTimerCreateWithHandler(
            kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + 60 * 60 * 24 * 365, 60 * 60 * 24 * 365, 0, 0
        ) { _ in
            MainActor.assumeIsolated {
                let ts = legacySignaledAt.exchange(0, ordering: .relaxed)
                guard ts > 0 else { return }
                let elapsedUs = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - ts) / 1_000.0
                beforeLatenciesUs.append(elapsedUs)
                if sawCommitAfterSignal { beforeAfterCommit += 1 } else { beforeBeforeCommit += 1 }
                legacyCompleted += 1
                if let t = legacyTimer {
                    CFRunLoopTimerSetNextFireDate(t, CFAbsoluteTimeGetCurrent() + 60 * 60 * 24 * 365)
                    beforeTimerSyscalls += 1
                }
            }
        }
        if let legacyTimer {
            CFRunLoopAddTimer(CFRunLoopGetMain(), legacyTimer, .commonModes)
        }
        defer { if let legacyTimer { CFRunLoopTimerInvalidate(legacyTimer) } }

        let obs1 = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault, CFRunLoopActivity.beforeWaiting.rawValue, true, 2_000_000
        ) { _, _ in
            MainActor.assumeIsolated {
                if legacySignaledAt.load(ordering: .relaxed) > 0 { sawCommitAfterSignal = true }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), obs1, .commonModes)
        defer { CFRunLoopObserverInvalidate(obs1) }

        let armLegacyTimer: @MainActor @Sendable () -> Void = {
            if let t = legacyTimer {
                CFRunLoopTimerSetNextFireDate(t, CFAbsoluteTimeGetCurrent())
                beforeTimerSyscalls += 1
            }
        }

        for i in 0..<rounds {
            let doneCount = i + 1
            sawCommitAfterSignal = false
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + .microseconds(400)) {
                legacySignaledAt.store(clock_gettime_nsec_np(CLOCK_UPTIME_RAW), ordering: .relaxed)
                CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                    MainActor.assumeIsolated { armLegacyTimer() }
                }
                CFRunLoopWakeUp(CFRunLoopGetMain())
            }
            let deadline = CFAbsoluteTimeGetCurrent() + 0.5
            while legacyCompleted < doneCount && CFAbsoluteTimeGetCurrent() < deadline {
                CFRunLoopRunInMode(.defaultMode, 0.01, false)
            }
        }

        // --- AFTER: direct CFRunLoopSource0 via CEFMessagePump + CEFRunLoopPumpTimer ---
        var afterBeforeCommit = 0
        var afterAfterCommit = 0
        var afterLatenciesUs: [Double] = []
        let timer = CEFRunLoopPumpTimer()
        let ledger = WakeupLedger()
        let gate = CEFPumpCrossThreadGate(ledger: ledger)
        let afterSignaledAt = Atomic<UInt64>(0)
        var afterSawCommit = false
        var afterCompleted = 0
        let pump = CEFMessagePump(work: {
            let ts = afterSignaledAt.exchange(0, ordering: .relaxed)
            guard ts > 0 else { return }
            let elapsedUs = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - ts) / 1_000.0
            afterLatenciesUs.append(elapsedUs)
            if afterSawCommit { afterAfterCommit += 1 } else { afterBeforeCommit += 1 }
            afterCompleted += 1
        }, safetyNet: .none, timer: timer, ledger: ledger, gate: gate)
        pump.start()
        defer { pump.stop() }
        // Drain startup pass.
        CFRunLoopRunInMode(.defaultMode, 0.05, true)

        let obs2 = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault, CFRunLoopActivity.beforeWaiting.rawValue, true, 2_000_000
        ) { _, _ in
            MainActor.assumeIsolated {
                if afterSignaledAt.load(ordering: .relaxed) > 0 { afterSawCommit = true }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), obs2, .commonModes)
        defer { CFRunLoopObserverInvalidate(obs2) }

        for i in 0..<rounds {
            let doneCount = i + 1
            afterSawCommit = false
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + .microseconds(400)) {
                afterSignaledAt.store(clock_gettime_nsec_np(CLOCK_UPTIME_RAW), ordering: .relaxed)
                _ = gate.signalImmediate()
            }
            let deadline = CFAbsoluteTimeGetCurrent() + 0.5
            while afterCompleted < doneCount && CFAbsoluteTimeGetCurrent() < deadline {
                CFRunLoopRunInMode(.defaultMode, 0.01, false)
            }
        }

        func pct(_ arr: [Double], _ q: Double) -> Double {
            guard !arr.isEmpty else { return 0 }
            let s = arr.sorted()
            return s[min(s.count - 1, Int(Double(s.count - 1) * q))]
        }
        print(String(
            format: "CEF-PUMP-BENCH BEFORE: preCommit=%d/%d timerSyscalls=%d p50=%.1fus p95=%.1fus | AFTER: preCommit=%d/%d timerSyscalls=%d p50=%.1fus p95=%.1fus",
            beforeBeforeCommit, rounds, beforeTimerSyscalls, pct(beforeLatenciesUs, 0.5), pct(beforeLatenciesUs, 0.95),
            afterBeforeCommit, rounds, timer.timerArmCalls + timer.timerDisarmCalls, pct(afterLatenciesUs, 0.5), pct(afterLatenciesUs, 0.95)
        ))

        #expect(beforeBeforeCommit == 0, "legacy PerformBlock + CFRunLoopTimer always misses the turn's BeforeWaiting commit")
        #expect(afterBeforeCommit == rounds, "CFRunLoopSource0 must deliver every immediate pass before BeforeWaiting (CA commit)")
        #expect(timer.timerArmCalls == 0 && timer.timerDisarmCalls == 0, "CFRunLoopSource0 immediate passes must make 0 timer syscalls")
    }
}
