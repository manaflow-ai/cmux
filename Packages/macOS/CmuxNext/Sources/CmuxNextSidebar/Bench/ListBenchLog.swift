#if DEBUG || CMUX_BENCH_HOOKS
import CmuxNextCompat
import Foundation

/// The list bench's results files, written off the main thread and in order: the `LISTBENCH` records
/// (`CMUX_LIST_BENCH_OUT`) and, beside them, `<out>.phases.jsonl` with one line per phase start and end and its wall
/// clock, so a screen recording of the run is cut by phase. Written between phases only: no frame is measured
/// while a line is written.
actor ListBenchLog {
    /// Appends `line` and a newline to `url` (made, with its folder, when missing).
    func append(_ line: String, to url: URL) {
        let data = Data(Array(line.utf8) + [0x0A])
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.blockingWrite(contentsOf: data)
        } else {
            try? FileManager.checked.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.blockingWrite(to: url)
        }
    }
}
#endif
