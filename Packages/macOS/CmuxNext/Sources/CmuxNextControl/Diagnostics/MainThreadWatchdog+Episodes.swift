import Darwin
import os
import CmuxNextCompat

extension MainThreadWatchdog {
    /// Writes one file per hang episode (``HangEpisodeRecorder``): the main thread's stack at
    /// the hang threshold, finalized with the duration once the main thread answers again.
    /// Nil (the default) writes nothing.
    public var episodes: HangEpisodeRecorder? {
        get { episodeSink.withLock { $0 } }
        set { episodeSink.withLock { $0 = newValue } }
    }

    /// Closes the open episode once the main thread moved past its beat or its run loop
    /// sleeps. A few atomic loads, and nothing when no episode is open. Watchdog thread only.
    func closeRecoveredEpisode(_ tracker: inout HangEpisodeTracker) {
        guard tracker.openBeat != nil else { return }
        let beat = beatSequence.load(ordering: .acquiring)
        for event in tracker.observe(beat: beat, busy: !mainAsleep.load(ordering: .acquiring), elapsedNanos: 0) {
            handle(event)
        }
    }

    /// A stall just crossed the hang threshold (once per stall): samples the main thread and
    /// every other thread, opens the hang file, and reports the hang (``onHang``) at most once
    /// per `hangReportInterval`. Watchdog thread only.
    func reportHang(beat: UInt64, elapsedNanos: UInt64, now: UInt64, sampler: ThreadStackSampler?, lastReportNanos: inout UInt64?) {
        let duration = Duration.nanoseconds(Int64(clamping: elapsedNanos))
        lastHangUptime.store(now, ordering: .releasing)
        // Our code or the Mac: main-thread CPU against wall time so far, and the host load (StallVerdict).
        let cpu = mainThreadCPU(sinceBeat: beat).map { Duration.nanoseconds(Int64(clamping: $0)) }
        let host = stallHost(beat: beat)
        let verdict = StallVerdict.classify(wall: duration, mainThreadCPU: cpu, host: host)
        let cause = StallCause.classify(verdict: verdict, wall: duration, mainThreadCPU: cpu,
                                        processCores: stallProcessCores(beat: beat), host: host)
        logger.fault("main thread hang: busy \(duration.fractionalMilliseconds, format: .fixed(precision: 0)) ms and counting, \(verdict.rawValue, privacy: .public) (\(cause?.rawValue ?? "unknown", privacy: .public)): main thread cpu \(cpu?.fractionalMilliseconds ?? -1, format: .fixed(precision: 0)) ms, host load \(host?.one ?? -1, format: .fixed(precision: 1)) on \(host?.cores ?? 0) cores")
        let due = lastReportNanos.map { now >= $0 &+ hangIntervalNanos } ?? true
        let sink = due ? onHang : nil
        let recorder = episodes
        guard sink != nil || recorder != nil else { return }
        // A fresh sample: the stall sample is from the first threshold, this one from the hang.
        // Taken only while the stall still runs: the beat is read while the main thread is suspended. A stall the
        // main thread is already ending is over: a sample now would catch its heartbeat logging it, and would
        // overwrite the stall sample it is about to copy, so the hang keeps that stall sample instead.
        var stillBlocked = endingBeat.load(ordering: .acquiring) != beat
        var open = BlockingOpenCall.none
        let sampled = stillBlocked ? sampler?.sample { _ in
            stillBlocked = beatSequence.load(ordering: .acquiring) == beat && endingBeat.load(ordering: .acquiring) != beat
            open = BlockingOpenCall.current()  // two atomic loads: safe while the main thread is suspended
        } ?? [] : []
        let addresses = stillBlocked ? sampled : stallSample(beat: beat, sampler: sampler)
        let blockingCall = stillBlocked ? (sampler == nil ? BlockingOpenCall.current() : open).summary : nil
        var hangLoad = load(beat: beat, cpuNanos: mainThreadCPU(sinceBeat: beat))
        hangLoad.blockingCall = blockingCall
        let others = sampler.map { ThreadStackSampler.sampleOtherThreads(excluding: $0.thread) } ?? []
        recorder?.begin(beat: beat, elapsed: duration, main: addresses, others: others, load: hangLoad)
        if let sink {
            lastReportNanos = now
            sink(Hang(duration: duration, addresses: addresses, otherThreads: others, blockingCall: blockingCall))
        }
    }

    /// A hang episode's checkpoint or end, to its file (``HangEpisodeTracker/Event/began``
    /// samples the stacks, in `checkHang`). An ended stall's duration is the exact one the main
    /// thread recorded when it resumed. Watchdog thread only.
    func handle(_ event: HangEpisodeTracker.Event) {
        switch event {
        case .began:
            break
        case let .progressed(beat, elapsed):
            episodes?.update(beat: beat, duration: .nanoseconds(Int64(clamping: elapsed)), ongoing: true,
                             load: load(beat: beat, cpuNanos: mainThreadCPU(sinceBeat: beat)))
        case let .ended(beat, lastElapsed):
            let (nanos, cpuNanos) = closeEpisodeMeasuring(beat: beat, lastElapsedNanos: lastElapsed)
            episodes?.update(beat: beat, duration: .nanoseconds(Int64(clamping: nanos)), ongoing: false,
                             load: load(beat: beat, cpuNanos: cpuNanos))
        }
    }

    /// The episode of `beat` ended: its exact length, which the main thread recorded in
    /// ``hangEnds`` when the stall ended (every stall of a hang's length, whether or not the
    /// watchdog had opened its episode yet), taken out of the list; else the last length the
    /// watchdog saw. Watchdog thread.
    func closeEpisode(beat: UInt64, lastElapsedNanos: UInt64) -> UInt64 {
        closeEpisodeMeasuring(beat: beat, lastElapsedNanos: lastElapsedNanos).nanos
    }

    /// ``closeEpisode(beat:lastElapsedNanos:)`` with the main thread's CPU over the stall, as
    /// the main thread measured it when the stall ended (nil when its end was not recorded).
    func closeEpisodeMeasuring(beat: UInt64, lastElapsedNanos: UInt64) -> (nanos: UInt64, cpuNanos: UInt64?) {
        let end = hangEnds.withLock { ends in ends.firstIndex { $0.beat == beat }.map { ends.remove(at: $0) } }
        guard let end, end.nanos >= lastElapsedNanos else { return (lastElapsedNanos, nil) }
        return (end.nanos, end.cpuNanos)
    }

    /// The host load the stall of `beat` is judged by: the highest read since the watchdog first
    /// sampled it (each checkpoint and its end read again), so a hang that began in a load storm
    /// stays `starved` when the storm is over by its end; the load now for any other beat.
    /// Watchdog thread only: it reads the host (the main thread takes the stored peak).
    func stallHost(beat: UInt64) -> HostLoad? {
        let now = readHostLoad()
        return stallEvents.withLock { base in
            guard base?.beat == beat else { return now }
            let peak = HostLoad.peak(base?.host, now)
            base?.host = peak
            return peak
        }
    }

    /// This process's CPU in cores since the watchdog first sampled the stall of `beat`; nil for
    /// any other beat or when unread (``StallCause``: a starved stall's own queues or the host).
    /// Watchdog thread only.
    func stallProcessCores(beat: UInt64) -> Double? {
        guard let counts = stallEvents.withLock({ $0?.beat == beat ? $0?.counts : nil }) else { return nil }
        return counts.processCores(to: readTaskEvents())
    }

    /// One check of a stall past its first sample: the host load (kept at its peak) and this
    /// process's counters now, read outside the lock, for the main thread to end the stall with
    /// (``StallReadings``). Watchdog thread only.
    func refreshStallReadings(beat: UInt64) {
        let host = readHostLoad(), counts = readTaskEvents()
        stallEvents.withLock { stored in
            guard var readings = stored, readings.beat == beat else { return }
            readings.host = HostLoad.peak(readings.host, host)
            readings.latest = counts
            stored = readings
        }
    }

    /// The hang of `beat`'s load so far: the main thread's CPU (`cpuNanos`), the process's
    /// page-ins and the host's memory since the watchdog first sampled the stall, and the most
    /// host load seen meanwhile. Watchdog thread only.
    func load(beat: UInt64, cpuNanos: UInt64?) -> HangLoad {
        let cpu = cpuNanos.map { Duration.nanoseconds(Int64(clamping: $0)) }
        let host = stallHost(beat: beat)
        guard let base = stallEvents.withLock({ $0 }), base.beat == beat, let counts = base.counts else {
            return HangLoad(mainThreadCPU: cpu, host: host)
        }
        var load = counts.load(to: readTaskEvents(), cpu: cpu)
        load.host = host
        if let start = base.memory, let now = HostMemory.current() { load.memory = HostMemoryDelta(from: start, to: now) }
        return load
    }

    /// The stack sampled during the stall of `beat` (the watchdog's own publish), for a hang seen only once
    /// that stall was ending: empty when none was. Watchdog thread only: it alone writes the sampler's buffer.
    func stallSample(beat: UInt64, sampler: ThreadStackSampler?) -> [UInt] {
        guard let sampler, publishedSampleBeat.load(ordering: .acquiring) == beat else { return [] }
        return sampler.copy(count: publishedSampleCount.load(ordering: .relaxed))
    }

    static func nanos(_ duration: Duration) -> UInt64 {
        UInt64(clamping: max(duration.wholeMilliseconds, 1)).saturatingMultiplication(1_000_000)
    }

    static func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }

    /// Main-thread CPU used since heartbeat `beat` began the stall (its
    /// `beatCPUNanos` stamp); nil when the reading failed or `beat` ended.
    func mainThreadCPU(sinceBeat beat: UInt64) -> UInt64? {
        let start = beatCPUNanos.load(ordering: .acquiring)
        guard beatSequence.load(ordering: .acquiring) == beat, let now = busy.mainThreadCPUNanos() else { return nil }
        return now > start ? now - start : 0
    }
}

/// What the watchdog thread read for one stall (``MainThreadWatchdog/stallEvents``): the base at
/// its first sample, the peak host load and the counters at its latest check since.
struct StallReadings: Sendable {
    var beat: UInt64
    var counts: TaskEventCounts?
    var memory: HostMemory?
    var host: HostLoad?
    /// The counters at the watchdog's latest check of the stall (nil: none past its first sample).
    var latest: TaskEventCounts?

    /// This process's CPU in cores from the first sample to the latest check; nil when unread.
    var processCores: Double? { counts?.processCores(to: latest) }
}
