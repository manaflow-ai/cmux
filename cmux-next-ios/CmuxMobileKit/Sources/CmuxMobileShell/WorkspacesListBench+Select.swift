// DEBUG builds only: the list bench's `select` phase (not in `allPhases`). The parity run's select clip showed the
// Metal list's frames stop for 135 to 270 ms just after the back from an opened workspace, where the UIKit list's
// stopped for about 100 ms; this phase does the same open and back in the bench, so a slot's `sample` can say what the
// main thread did then.
#if os(iOS) && DEBUG
import CmuxMobileModel
import QuartzCore

extension WorkspacesListBench {
    /// A row in view opened as its tap opens it (`openWorkspace`: seen, then pushed on the stack), and 1.5 s later the
    /// back the stack writes (`workspacesStackWrote`). The record is the back alone: from the pop to 1.5 s after it,
    /// in display ticks for both lists (the Metal list draws nothing while it is off screen, so its own present times
    /// would start at its first frame back). `LISTBENCH-SELECT open|back ID TIME` marks the steps.
    func select() async {
        guard let surface = await waitForSurface(), let scroll = surface.benchScrollView else { return fail("select", "no scroll view") }
        place(scroll, fraction: 0)
        try? await Task.sleep(for: .milliseconds(800))
        let store = shell.store
        guard let ws = surface.benchVisibleRowIDs().compactMap({ store.workspace(id: $0) }).first else {
            return fail("select", "no row in view")
        }
        mark("LISTBENCH-SELECT open \(ws.id) \(String(format: "%.3f", CACurrentMediaTime()))")
        store.markSeen(ws.id)
        shell.workspacesPath.append(ws)
        try? await Task.sleep(for: .milliseconds(1500))
        begin("select")
        mark("LISTBENCH-SELECT back \(ws.id) \(String(format: "%.3f", CACurrentMediaTime()))")
        shell.workspacesStackWrote([])
        try? await Task.sleep(for: .milliseconds(1500))
        _ = countingSurface()?.benchTakePresentedTimes()
        end()
    }
}
#endif
