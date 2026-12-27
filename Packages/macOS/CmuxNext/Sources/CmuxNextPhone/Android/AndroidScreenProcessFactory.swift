import CmuxNextCompat
import CmuxNextWakeups
import CoreMedia
import Foundation

/// Owned off-main `adb screenrecord` process builder and launcher for ``AndroidScreenStream``.
nonisolated struct AndroidScreenProcessFactory: Sendable {
    let adb: String
    let serial: String
    let launcher: ProcessLauncher

    @concurrent
    func start(
        onSamples: @escaping @Sendable ([AndroidFrameAssembler.Sample]) -> Void,
        onExit: @escaping @Sendable (Process, Int32) -> Void,
        onLaunchFailure: @escaping @Sendable (Process, String) -> Void
    ) async -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: adb)
        process.arguments = ["-s", serial, "exec-out", "screenrecord", "--output-format=h264", "--bit-rate", "8000000", "-"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let decoder = AndroidFrameAssembler()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data: Data
            switch handle.readReady() {
            case .bytes(let ready): data = ready
            case .retry: return
            case .end: handle.readabilityHandler = nil; try? handle.close(); return
            }
            let samples = decoder.samples(from: data)
            guard !samples.isEmpty else { return }
            onSamples(samples)
        }
        let reader = pipe.fileHandleForReading
        process.terminationHandler = { finished in
            // screenrecord restarts every few minutes; an adb helper holding its stdout would keep one pipe per restart.
            ChildOutputEnds.closeAfterExit(reading: [reader])
            onExit(finished, finished.terminationStatus)
        }
        // The spawn runs off main, in order with a later stop's terminate.
        let writer = pipe.fileHandleForWriting
        launcher.launch(process) { error in
            // It never ran: the write end is still ours, so no end of file would ever come.
            ChildOutputEnds.closeNow(reading: [reader], writing: [writer])
            onLaunchFailure(process, error.localizedDescription)
        }
        return process
    }
}
