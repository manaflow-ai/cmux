import AppKit
import CmuxNextActions
@testable import CmuxNextPalette
import CmuxNextTestSupport
import Foundation
import Testing

/// Scratch duress measurement for cmux#57845 (Lawrence, 2026-11-26: "on cmd p, the workspace pill takes an additional
/// frame to come in. prob similar with other things like cmd shift A"). Every core but one is kept busy, and the main
/// run loop carries a stream of 4 ms main-actor jobs (a long live session's chat chunks); each open (Cmd-P, then
/// Cmd-Shift-A) is checked for the scope pill at the moment the panel is ordered front, and timed. Prints one
/// `PFF-DURESS {...}` line; it never fails, so the same file reads both arms.
@MainActor
@Suite(.paletteRanker, .serialized, .closesItsWindows)
struct PaletteScopeChipFirstFrameDuressTests {
    @MainActor private final class Workspaces: PaletteWorkspaceSource {
        var workspaces: [PaletteWorkspace] = [PaletteWorkspace(id: "w1", title: "Backend"), PaletteWorkspace(id: "w2", title: "Docs")]
        func selectWorkspace(id: String) {}
        func renameWorkspace(id: String, to title: String) {}
        func closeWorkspace(id: String) {}
    }

    final class Spin: @unchecked Sendable { var stop = false }

    private static func drawnChips(_ palette: PaletteController) -> Int {
        guard let content = palette.visiblePanel?.contentView as? PaletteContentView else { return 0 }
        return content.searchBar.subviews.compactMap { $0 as? PaletteScopeChipsView }.filter { !$0.isHidden }
            .reduce(0) { $0 + $1.subviews.count }
    }

    /// Opens of ACTION, OPENS times: how many drew the pill in the open's own turn, and the open's ms (p50, p99).
    private static func measure(_ action: ActionID, opens: Int) -> (drawn: Int, p50: Double, p99: Double) {
        var drawn = 0
        var ms: [Double] = []
        for _ in 0..<opens {
            _ = NSApplication.shared
            let palette = PaletteController(registry: .standard(), sources: PaletteSources(workspaces: Workspaces()),
                                            frecencyPersistence: nil)
            palette.bindRegistryActions()
            let t0 = DispatchTime.now().uptimeNanoseconds
            _ = palette.registry.perform(action)
            ms.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
            if drawnChips(palette) > 0 { drawn += 1 }
            palette.closeForTest()
            // One run-loop turn with the session's queued main-actor work, as between two keypresses.
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        ms.sort()
        return (drawn, ms[ms.count / 2], ms[min(ms.count - 1, Int(Double(ms.count) * 0.99))])
    }

    @Test func pillInTheFirstFrameUnderDuress() {
        let spin = Spin()
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let busy = max(1, cores - 1)
        for _ in 0..<busy {
            Thread.detachNewThread { var x: UInt64 = 0; while !spin.stop { x &+= 1 } }
        }
        // A long live session: a 4 ms main-actor chunk every 5 ms for the whole run.
        let stream = Timer(timeInterval: 0.005, repeats: true) { _ in
            let end = DispatchTime.now().uptimeNanoseconds + 4_000_000
            while DispatchTime.now().uptimeNanoseconds < end {}
        }
        RunLoop.main.add(stream, forMode: .common)
        defer { stream.invalidate(); spin.stop = true }
        let opens = 50
        let p = Self.measure("goToWorkspace", opens: opens)
        let a = Self.measure("search.chats", opens: opens)
        print("PFF-DURESS {\"cores\":\(cores),\"busy\":\(busy),\"stream\":\"4ms/5ms main\",\"opens\":\(opens),"
              + "\"cmdP_drawn\":\(p.drawn),\"cmdP_open_ms_p50\":\(p.p50),\"cmdP_open_ms_p99\":\(p.p99),"
              + "\"cmdShiftA_drawn\":\(a.drawn),\"cmdShiftA_open_ms_p50\":\(a.p50),\"cmdShiftA_open_ms_p99\":\(a.p99)}")
    }
}
