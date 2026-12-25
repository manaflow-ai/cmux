public import Foundation

/// How the app's previous run ended, from its run marker (`PreviousRun` in the app): the facts the out-of-memory
/// report reads at the next launch.
public nonisolated struct PreviousRunEnd: Sendable, Equatable {
    public var pid: Int32
    public var launched: Date
    /// It ended with no fatal signal, no uncaught exception and no quit anyone asked for: a SIGKILL (jetsam, Force
    /// Quit, `kill -9`) or a power loss. Only a run that had crash reports on counts: turning reports on later never
    /// sends what happened while they were off (as `SystemCrashForwarder`).
    public var unexplained: Bool
    /// Its last crash context: footprint, peak, memory pressure level, and when it was taken.
    public var context: CrashContext?

    public init(pid: Int32, launched: Date, signal: Int32?, exception: Bool, quitting: Bool?, context: CrashContext?) {
        self.pid = pid
        self.launched = launched
        unexplained = signal == nil && !exception && quitting != true && context?.reporting == true
        self.context = context
    }

    /// The memory report for this end, nil when it did not end out of memory.
    ///
    /// - A jetsam record killed its pid (`jetsamKill`): a `jetsam_kill` with the record's reason, footprint at the
    ///   kill, peak and uptime.
    /// - Else an unexplained end at critical pressure, after a last footprint of at least `highFootprintMegabytes`,
    ///   or at warning pressure after a lifetime peak that high: a `previous_oom` with the last footprint, the peak,
    ///   the pressure level and the uptime to the last context. Force Quit in the "Your system has run out of
    ///   application memory" window ends this way. A Force Quit at warning pressure with a small peak, or after a
    ///   peak hours ago at normal pressure, is not memory.
    ///
    /// - Parameters:
    ///   - jetsamKill: The jetsam record's entry for this run's pid, when one killed it.
    ///   - processName: The app's executable name.
    ///   - highFootprintMegabytes: The footprint that counts as an OOM without pressure.
    public func memoryExit(jetsamKill: JetsamEventRecord.Process?, processName: String,
                           highFootprintMegabytes: Int = MemoryPressureReporter.defaultHighFootprintMegabytes) -> MemoryPressureReport? {
        guard unexplained else { return nil }
        let footprint = context?.footprintMegabytes ?? 0
        let peak = max(footprint, context?.footprintPeakMegabytes ?? 0)
        let pressure = context?.memoryPressure
        if let kill = jetsamKill, kill.pid == pid, let reason = kill.reason {
            return MemoryPressureReport(kind: .jetsamKill, footprintMegabytes: kill.footprintMegabytes, exit: MemoryExit(
                process: kill.name, jetsamReason: reason, peakFootprintMegabytes: max(kill.peakFootprintMegabytes, peak),
                uptimeSeconds: kill.uptimeSeconds, memoryPressure: pressure))
        }
        guard pressure == "critical" || footprint >= highFootprintMegabytes || (pressure != nil && peak >= highFootprintMegabytes)
        else { return nil }
        // A lower bound: the last marker write (an action, a pressure change, the 60 s survival mark).
        let uptime = context.map { Int(max(0, ($0.measured ?? $0.updated).timeIntervalSince(launched))) }
        return MemoryPressureReport(kind: .previousOOM, footprintMegabytes: footprint, exit: MemoryExit(
            process: processName, peakFootprintMegabytes: peak > 0 ? peak : nil, uptimeSeconds: uptime, memoryPressure: pressure))
    }
}

public extension MemoryPressureReporter {
    /// Sends the report of the app's previous run when it ended out of memory (``PreviousRunEnd/memoryExit``),
    /// off the main thread: the jetsam records are read only for an unexplained end, and only with crash reports on.
    /// A record's kill counts only for the app's own executable (its Mach-O UUID): a reused pid is another process.
    func reportPreviousRun(_ end: PreviousRunEnd, processName: String = ProcessInfo.processInfo.processName,
                           executable: URL? = Bundle.main.executableURL, jetsamRecords: URL = JetsamEventRecord.standardDirectory) {
        guard isReporting, end.unexplained else { return }
        let threshold = highFootprintMegabytes
        Task.detached(priority: .utility) {
            let uuids = Set(executable.map(MachOUUID.read) ?? [])
            let kill = JetsamEventRecord.kill(of: end.pid, uuids: uuids, since: end.launched, in: jetsamRecords)
            if let report = end.memoryExit(jetsamKill: kill, processName: processName, highFootprintMegabytes: threshold) {
                self.notePreviousExit(report)
            }
        }
    }
}
