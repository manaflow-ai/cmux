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

        // Drain the startup immediate pass.
        while runs < 1 {
            CFRunLoopRunInMode(.defaultMode, 0.05, true)
        }
        // Drive 100 immediate requests (like 120 Hz scroll/compositor continuations).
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

    @Test func crossThreadImmediateRunsBeforeBeforeWaitingCommitInSameTurn() async {
        let timer = CEFRunLoopPumpTimer()
        let ledger = WakeupLedger()
        let gate = CEFPumpCrossThreadGate(ledger: ledger)
        var events: [String] = []
        let pump = CEFMessagePump(work: { events.append("work") }, safetyNet: .none, timer: timer, ledger: ledger, gate: gate)
        pump.start()
        defer { pump.stop() }

        // Drain startup pass first.
        while events.isEmpty {
            CFRunLoopRunInMode(.defaultMode, 0.05, true)
        }
        events.removeAll()

        // Observe BeforeWaiting at Core Animation's commit order (2_000_000).
        let observer = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault, CFRunLoopActivity.beforeWaiting.rawValue, true, 2_000_000
        ) { _, _ in
            MainActor.assumeIsolated { events.append("beforeWaiting") }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        defer { CFRunLoopObserverInvalidate(observer) }

        // Signal immediate work from a background thread (simulating Chrome_IOThread / Viz IPC).
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let thread = Thread {
                let signaled = gate.signalImmediate()
                precondition(signaled, "expected attached immediate source")
                done.resume()
            }
            thread.start()
        }

        // One run-loop turn must execute `work` in __CFRunLoopDoSources0 BEFORE `beforeWaiting`.
        CFRunLoopRunInMode(.defaultMode, 0.05, false)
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
        #expect(gate.signalImmediate())
        #expect(gate.immediatePending)
        #expect(pump.runIfDue(), "runIfDue should drain pending cross-thread immediate work")
        #expect(runs == 2)
        #expect(!gate.immediatePending)

        // When the already-signaled source0 runs next, it must see nothing due and NOT double-run work().
        CFRunLoopRunInMode(.defaultMode, 0.01, true)
        #expect(runs == 2, "source0 must not double-run work already drained by runIfDue")
    }

    @Test func nestedRunLoopReentryDefersImmediateUntilOuterPassEnds() {
        let timer = CEFRunLoopPumpTimer()
        let ledger = WakeupLedger()
        let gate = CEFPumpCrossThreadGate(ledger: ledger)
        var runs = 0
        var nestedRan = false
        let pump = CEFMessagePump(work: {
            runs += 1
            if runs == 2 {
                // Simulate an off-main immediate signal arriving while a nested modal/menu loop runs.
                _ = gate.signalImmediate()
                CFRunLoopRunInMode(.defaultMode, 0.005, true)
                nestedRan = true
            }
        }, safetyNet: .none, timer: timer, ledger: ledger, gate: gate)
        pump.start()
        defer { pump.stop() }

        while runs < 1 {
            CFRunLoopRunInMode(.defaultMode, 0.05, true)
        }
        pump.request(milliseconds: 0)
        let deadline = CFAbsoluteTimeGetCurrent() + 0.5
        while runs < 3 && CFAbsoluteTimeGetCurrent() < deadline {
            CFRunLoopRunInMode(.defaultMode, 0.01, true)
        }
        #expect(nestedRan)
        #expect(runs == 3, "deferred immediate work must run after outer pass ends")
        #expect(pump.stats.reentrantFires >= 1)
    }

    @Test func delayedRequestUsesTimerAndImmediateSupersedesIt() {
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
        // Delayed request arms CFRunLoopTimer.
        pump.request(milliseconds: 500)
        #expect(timer.timerArmCalls == 1)

        // Immediate request disarms the delayed timer once and runs via source0.
        pump.request(milliseconds: 0)
        #expect(timer.timerDisarmCalls == 1)
        let deadline = CFAbsoluteTimeGetCurrent() + 0.5
        while runs < 2 && CFAbsoluteTimeGetCurrent() < deadline {
            CFRunLoopRunInMode(.defaultMode, 0.01, true)
        }
        #expect(runs == 2)
        #expect(timer.timerArmCalls == 1)

        // After stop(), cross-thread immediate signal is refused and runs nothing.
        pump.stop()
        #expect(!gate.signalImmediate())
        CFRunLoopRunInMode(.defaultMode, 0.01, true)
        #expect(runs == 2)
    }
}

extension CEFPumpSource0Tests {
    /// Same-harness before/after comparison on the real macOS main run loop:
    /// - BEFORE (legacy): cross-thread `CFRunLoopPerformBlock` -> `CFRunLoopTimerSetNextFireDate(now + 0)` -> `__CFRunLoopDoTimers`
    /// - AFTER (this PR): cross-thread `CEFPumpCrossThreadGate.signalImmediate()` -> `CFRunLoopSource0` -> `__CFRunLoopDoSources0`
    /// Measures same-turn pre-CA-commit delivery rate, `CFRunLoopTimer` syscalls, and signal-to-work latency under 120 Hz scroll load.
    @Test func source0BeatsPerformBlockPlusTimerUnder120HzDuress() async {
        let rounds = 120

        // --- BEFORE: legacy CFRunLoopPerformBlock -> CFRunLoopTimer(now + 0) double-hop ---
        var beforeBeforeCommit = 0
        var beforeAfterCommit = 0
        var beforeLatenciesUs: [Double] = []
        var beforeTimerSyscalls = 0
        do {
            var workPending = false
            var signaledAt: UInt64 = 0
            var sawCommitAfterSignal = false
            var completed = 0
            var legacyTimer: CFRunLoopTimer?
            legacyTimer = CFRunLoopTimerCreateWithHandler(
                kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + 1e10, 1e10, 0, 0
            ) { _ in
                MainActor.assumeIsolated {
                    guard workPending else { return }
                    let elapsedUs = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - signaledAt) / 1_000.0
                    beforeLatenciesUs.append(elapsedUs)
                    if sawCommitAfterSignal { beforeAfterCommit += 1 } else { beforeBeforeCommit += 1 }
                    workPending = false
                    // Legacy fire() disarms before work and rearms after
                    if let t = legacyTimer {
                        CFRunLoopTimerSetNextFireDate(t, CFAbsoluteTimeGetCurrent() + 1e10)
                        beforeTimerSyscalls += 1
                    }
                    completed += 1
                }
            }
            CFRunLoopAddTimer(CFRunLoopGetMain(), legacyTimer, .commonModes)
            let obs = CFRunLoopObserverCreateWithHandler(
                kCFAllocatorDefault, CFRunLoopActivity.beforeWaiting.rawValue, true, 2_000_000
            ) { _, _ in
                MainActor.assumeIsolated { if workPending { sawCommitAfterSignal = true } }
            }
            CFRunLoopAddObserver(CFRunLoopGetMain(), obs, .commonModes)
            defer {
                if let t = legacyTimer { CFRunLoopTimerInvalidate(t) }
                CFRunLoopObserverInvalidate(obs)
            }

            let target = rounds
            for i in 0..<target {
                let doneCount = i + 1
                sawCommitAfterSignal = false
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    let thread = Thread {
                        let ts = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                            MainActor.assumeIsolated {
                                signaledAt = ts
                                workPending = true
                                if let t = legacyTimer {
                                    CFRunLoopTimerSetNextFireDate(t, CFAbsoluteTimeGetCurrent())
                                    beforeTimerSyscalls += 1
                                }
                            }
                        }
                        CFRunLoopWakeUp(CFRunLoopGetMain())
                        done.resume()
                    }
                    thread.start()
                }
                let deadline = CFAbsoluteTimeGetCurrent() + 0.5
                while completed < doneCount && CFAbsoluteTimeGetCurrent() < deadline {
                    CFRunLoopRunInMode(.defaultMode, 0.01, false)
                }
            }
        }

        // --- AFTER: direct CFRunLoopSource0 via CEFMessagePump + CEFRunLoopPumpTimer ---
        var afterBeforeCommit = 0
        var afterAfterCommit = 0
        var afterLatenciesUs: [Double] = []
        let timer = CEFRunLoopPumpTimer()
        let ledger = WakeupLedger()
        let gate = CEFPumpCrossThreadGate(ledger: ledger)
        var afterSignaledAt: UInt64 = 0
        var afterSawCommit = false
        var afterCompleted = 0
        let pump = CEFMessagePump(work: {
            if afterSignaledAt > 0 {
                let elapsedUs = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - afterSignaledAt) / 1_000.0
                afterLatenciesUs.append(elapsedUs)
                if afterSawCommit { afterAfterCommit += 1 } else { afterBeforeCommit += 1 }
                afterSignaledAt = 0
                afterCompleted += 1
            }
        }, safetyNet: .none, timer: timer, ledger: ledger, gate: gate)
        pump.start()
        defer { pump.stop() }
        // Drain startup pass
        CFRunLoopRunInMode(.defaultMode, 0.05, true)

        let obs2 = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault, CFRunLoopActivity.beforeWaiting.rawValue, true, 2_000_000
        ) { _, _ in
            MainActor.assumeIsolated { if afterSignaledAt > 0 { afterSawCommit = true } }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), obs2, .commonModes)
        defer { CFRunLoopObserverInvalidate(obs2) }

        for i in 0..<rounds {
            let doneCount = i + 1
            afterSawCommit = false
            // Launch background thread that records monotonic timestamp in an atomic and signals source0 directly.
            let tsBox = Atomic<UInt64>(0)
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                let thread = Thread {
                    tsBox.store(clock_gettime_nsec_np(CLOCK_UPTIME_RAW), ordering: .relaxed)
                    _ = gate.signalImmediate()
                    done.resume()
                }
                thread.start()
            }
            afterSignaledAt = tsBox.load(ordering: .relaxed)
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
