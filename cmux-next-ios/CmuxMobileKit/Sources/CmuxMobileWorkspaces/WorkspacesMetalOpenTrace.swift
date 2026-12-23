// DEBUG builds under the list bench with CMUX_LIST_BENCH_OPEN_TRACE=1 only: the Metal Workspaces list's first seconds
// on screen, frame by frame, for the open's search-drawer tuck. The n5000 clip at 69ac7ef7 showed one frame drawn a
// drawer's height past the list's top, which the UIKit list never draws; these lines say which step drew it.
#if os(iOS) && DEBUG
@preconcurrency import CmuxMetalList
@preconcurrency import CmuxMetalListCore
import CmuxMobileDesign
import UIKit

/// `LISTBENCH-TRACE MS WHAT off=… top=… size=… engOff=… engTop=… [row=ID@Y]`, appended to the bench's log after the
/// window: MS from the first event with the list in a window; `off`, `top`, `size`: the scroll view's offset, adjusted
/// top inset and content height; `engOff`, `engTop`: the engine's offset and top room; `row`: a drawn frame's topmost
/// row and its viewport y. `tuck…`: the pull-down search's own steps.
@MainActor
final class WorkspacesMetalOpenTrace {
    static let isOn = ProcessInfo.processInfo.environment["CMUX_LIST_BENCH_OPEN_TRACE"] == "1"
    private static let window: CFTimeInterval = 4
    private var start: CFTimeInterval?
    private var lines: [String] = []
    private weak var list: MetalListView?

    func watch(_ list: MetalListView) {
        guard Self.isOn else { return }
        self.list = list
        PullDownSearchTrace.hook = { [weak self] text in self?.note(text) }
    }

    func note(_ what: String) {
        guard Self.isOn, let list, list.window != nil else { return }
        let now = CACurrentMediaTime()
        if start == nil {
            start = now
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.window + 0.5) { [weak self] in self?.flush() }
        }
        guard let start, now - start < Self.window else { return }
        let scroll = list.scrollView
        lines.append(String(format: "LISTBENCH-TRACE %.1f %@ off=%.1f top=%.1f size=%.0f engOff=%.1f engTop=%.1f",
                            (now - start) * 1000, what, scroll.contentOffset.y, scroll.adjustedContentInset.top,
                            scroll.contentSize.height, list.engine.offset, list.engine.contentInsetTop))
    }

    func drawn(_ frame: ListFrame) {
        guard Self.isOn else { return }
        let top = frame.rows.min { $0.origin.y < $1.origin.y }
        note("frame row=\(top?.id ?? "-")@\(String(format: "%.1f", top?.origin.y ?? -1))")
    }

    private func flush() {
        guard !lines.isEmpty else { return }
        let environment = ProcessInfo.processInfo.environment
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let out = environment["CMUX_LIST_BENCH_OUT"].map { URL(fileURLWithPath: $0) }
            ?? documents.appendingPathComponent("list-bench.jsonl")
        let url = out.deletingPathExtension().appendingPathExtension("log")
        let data = Data((lines.joined(separator: "\n") + "\n").utf8)
        lines.removeAll()
        if let handle = try? FileHandle(forWritingTo: url) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.close()
        }
    }
}
#endif
