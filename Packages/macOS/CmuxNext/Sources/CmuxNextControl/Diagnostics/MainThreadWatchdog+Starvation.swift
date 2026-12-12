import Dispatch
import Foundation
import os
import CmuxNextCompat
import CmuxNextSettings
import CmuxNextWakeups

extension MainThreadWatchdog {
    /// Starts the starvation probe (``Configuration/starvationProbeInterval``): a utility-queue
    /// check, once per interval while the watchdog runs, that reads the host load and, only while it is above the core count, sends the
    /// main queue one block and times its answer. The heartbeat reads a main thread asleep in
    /// its event wait as idle, so an idle main thread the Mac gives no CPU (the Dock's
    /// "Application Not Responding" with no hang file, cmuxterm-hq#8504) is seen only this way.
    func startStarvationProbe() {
        guard let interval = configuration.starvationProbeInterval else { return }
        scheduleProbe(after: interval, interval: interval)
    }

    /// One-shot deadline, re-armed after each check until stop() (``DemandTimer``: the wakeup
    /// ledger counts it under its owner).
    private func scheduleProbe(after delay: Duration, interval: Duration) {
        probeTimer.schedule(after: delay) { [weak self] in
            guard let self, running.load(ordering: .acquiring) else { return }
            let host = probeTick()
            scheduleProbe(after: Self.nextProbeDelay(interval: interval, host: host), interval: interval)
        }
    }

    /// The wait before the next check, after one that read `host`: `interval`, or ``calmProbeFactor`` times it
    /// while the host's one-minute load is at most half its cores (``HostLoad/isCalm``). A starved main thread
    /// needs more runnable threads than cores, and from half the cores the one-minute load needs 24 s of twice
    /// the cores, or 13 s of three times, to pass them (60 s × ln((k − ½) / (k − 1)) at k times the cores), so on
    /// a calm host the 5 s checks only woke an idle app: 0.16/s of its 1.4/s on cmux20-bench (2026-12-03). A
    /// harder spike (load 501 on 10 cores, cmuxterm-hq#8670) is seen up to 10 s later, and it lasted minutes.
    static func nextProbeDelay(interval: Duration, host: HostLoad?) -> Duration {
        host?.isCalm == true ? interval * calmProbeFactor : interval
    }

    /// How much longer the probe waits on a calm host (``nextProbeDelay(interval:host:)``).
    static let calmProbeFactor = 3

    /// How early a check may run on another wake: half a calm host's 15 s wait, so a calm check rides any wake of
    /// its second half (with 2.5 s it still fired on its own about every 18 s at idle: 0.055 wakeups/s on the
    /// cmux20-bench ledger, 2026-12-05). A busy host's 5 s wait is shorter than this, so its checks keep their deadline.
    static let probeEarly = Duration.milliseconds(7_500)

    /// The probe's deadline (tests pass a manual clock, their own ledger and coalescer).
    static func makeProbeTimer(clock: any Clock<Duration> = ContinuousClock(), ledger: WakeupLedger = .shared,
                               coalescer: WakeCoalescer? = nil) -> DemandTimer {
        DemandTimer(owner: "MainThreadWatchdog.starvationProbe", clock: clock, ledger: ledger,
                    early: probeEarly, coalescer: coalescer)
    }

    /// One probe check (utility queue): nothing reaches the main thread unless the host is overloaded. Returns the
    /// load it read (nil when `getloadavg` fails), which sets the wait before the next check.
    @discardableResult
    private func probeTick() -> HostLoad? {
        let host = HostLoad.current()
        guard let host, host.isOverloaded,
              probeOutstanding.compareExchange(expected: false, desired: true, ordering: .acquiringAndReleasing).exchanged
        else { return host }
        let sentAt = uptime()
        let cpuAt = busy.mainThreadCPUNanos()
        let memoryAt = HostMemory.current()
        let countsAt = TaskEventCounts.current()
        // main-async-allow: the probe measures the main dispatch queue's own answer delay, so it must be a raw GCD hop (no scheduler between).
        DispatchQueue.main.async { [self] in
            let answeredAt = uptime()
            let delay = answeredAt > sentAt ? answeredAt - sentAt : 0
            let cpuNow = busy.mainThreadCPUNanos()
            let cpu = cpuAt.flatMap { start in cpuNow.map { $0 > start ? $0 - start : 0 } }
            noteProbeAnswered(sentAt: sentAt, delayNanos: delay, cpuNanos: cpu, memoryAt: memoryAt,
                              processCores: { countsAt?.processCores(to: TaskEventCounts.current()) },
                              host: { HostLoad.peak(host, HostLoad.current()) })
        }
        return host
    }

    /// The main queue answered a probe sent at `sentAt` after `delayNanos`, with the main thread
    /// using `cpuNanos` meanwhile on a host at `host` load (`memoryAt`: the host's memory when it
    /// was sent, the base of the hang file's memory line; `processCores`: this process's CPU in cores
    /// since it was sent, read off the main thread, which tells our own queues from the host's load). A delay past the hang threshold (2 s)
    /// with a `starved` verdict is recorded: a stall record, a fault line and a hang file. A
    /// `blocked` delay is the stall path's to record, and a hang reported meanwhile already has
    /// its record. Check for overlap at answer time so a later hang cannot suppress this one.
    func noteProbeAnswered(sentAt: UInt64, delayNanos: UInt64, cpuNanos: UInt64?, memoryAt: HostMemory? = nil,
                           observedAt: Date = Date(), processCores: @escaping @Sendable () -> Double? = { nil },
                           host: @escaping @Sendable () -> HostLoad?) {
        guard delayNanos >= hangNanos, lastHangUptime.load(ordering: .acquiring) < sentAt else {
            probeOutstanding.store(false, ordering: .releasing)
            return
        }
        probeReportQueue.async { [self] in
            defer { probeOutstanding.store(false, ordering: .releasing) }
            recordStarvation(sentAt: sentAt, delayNanos: delayNanos, cpuNanos: cpuNanos, memoryAt: memoryAt,
                             observedAt: observedAt, processCores: processCores(), host: host())
        }
    }

    private func recordStarvation(sentAt: UInt64, delayNanos: UInt64, cpuNanos: UInt64?, memoryAt: HostMemory?,
                                  observedAt: Date, processCores: Double?, host: HostLoad?) {
        let duration = Duration.nanoseconds(Int64(clamping: delayNanos))
        let cpu = cpuNanos.map { Duration.nanoseconds(Int64(clamping: $0)) }
        guard StallVerdict.classify(wall: duration, mainThreadCPU: cpu, host: host) == .starved else { return }
        var details: [String: JSONValue] = ["verdict": .string(StallVerdict.starved.rawValue), "source": .string("starvation_probe")]
        let cause = StallCause.classify(verdict: .starved, wall: duration, mainThreadCPU: cpu, processCores: processCores, host: host)
        if let cause { details["cause"] = .string(cause.rawValue) }
        if let processCores { details["process_cores"] = .number(processCores) }
        if let host {
            details["host_load_1m"] = .number(host.one)
            details["host_cores"] = .number(Double(host.cores))
        }
        let record = log.append(startUptimeNanos: sentAt, duration: duration, cpu: cpu ?? .zero, addresses: [], details: details)
        logger.fault("main thread starved: the main queue answered after \(duration.fractionalMilliseconds, format: .fixed(precision: 0)) ms with \(cpu?.fractionalMilliseconds ?? -1, format: .fixed(precision: 0)) ms of main-thread cpu, host load \(host?.one ?? -1, format: .fixed(precision: 1)) on \(host?.cores ?? 0) cores (\(cause == .ownQueues ? "our own threads held the cores" : "the Mac, not our code", privacy: .public); hang \(record.sequence))")
        if let recorder = episodes {
            // Below the nested runs' keys (which count down from the top), far above heartbeat beats.
            let key = UInt64.max / 2 - probeSequence.add(1, ordering: .relaxed).newValue
            let memory = memoryAt.flatMap { start in HostMemory.current().map { HostMemoryDelta(from: start, to: $0) } }
            let load = HangLoad(mainThreadCPU: cpu, host: host, memory: memory, processCores: processCores)
            recorder.begin(beat: key, elapsed: duration, main: [], others: [], load: load, observedAt: observedAt)
            recorder.update(beat: key, duration: duration, ongoing: false, load: load)
        }
    }
}
