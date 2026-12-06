import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation
import Testing

/// Main-thread cost of one sidebar list reload with 200 workspaces, unchanged and with one row changed, plus how many
/// times the fold rules' reply cache was consulted (each consult builds and hashes a list's whole `ListRule`).
/// Opt in: `CMUX_SIDEBAR_RELOAD_BENCH=1` (a timing, not a check; CI runs it only when asked).
@MainActor struct SidebarReloadFoldBench {
    static let runs = 200

    static func sections(done flipped: Bool) -> [SidebarSection] {
        (0..<10).map { m in
            let machine = SidebarMachine(id: MachineID("bench-m\(m)"), name: "mac \(m)", kind: .cloud)
            let rows = (0..<20).map { r in
                var ws = SidebarWorkspace(id: WorkspaceID("bench-\(m)-\(r)"), title: "workspace \(m)-\(r)")
                if r % 5 == 4 || (flipped && m == 3 && r == 0) { ws.taskStatus = .done }
                return SidebarNode.workspace(ws)
            }
            return SidebarSection(kind: .machine(machine), nodes: rows)
        }
    }

    static func microseconds(_ body: () -> Void) -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        body()
        return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000
    }

    static func report(_ name: String, _ samples: [Double], asks: Int) {
        let sorted = samples.sorted()
        let median = sorted[sorted.count / 2], p90 = sorted[sorted.count * 9 / 10]
        let line = String(format: "BENCH sidebar-reload %@ n=%d median_us=%.1f p90_us=%.1f fold_cache_asks_per_reload=%.1f",
                          name, samples.count, median, p90, Double(asks) / Double(samples.count))
        print(line)
        if let out = ProcessInfo.processInfo.environment["FAST_CHECKS_OUT"] {
            let url = URL(fileURLWithPath: out).appendingPathComponent("sidebar-reload-bench.txt")
            let old = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            try? (old + line + "\n").write(to: url, atomically: true, encoding: .utf8)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CMUX_SIDEBAR_RELOAD_BENCH"] == "1"))
    func reloadWith200Workspaces() {
        _ = NSApplication.shared
        let model = SidebarModel(sections: Self.sections(done: false))
        let sidebar = SidebarView(model: model, design: DesignSettings())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 900), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = sidebar
        sidebar.frame = NSRect(x: 0, y: 0, width: 260, height: 900)
        sidebar.renderNow()
        sidebar.layoutSubtreeIfNeeded()
        for _ in 0..<20 { sidebar.list.reload(animated: false) } // warm

        var asks = model.listRules.asks
        let unchanged = (0..<Self.runs).map { _ in Self.microseconds { sidebar.list.reload(animated: false) } }
        Self.report("unchanged", unchanged, asks: model.listRules.asks - asks)

        asks = model.listRules.asks
        let changed = (0..<Self.runs).map { run in
            model.sections = Self.sections(done: run % 2 == 0)
            return Self.microseconds { sidebar.list.reload(animated: false) }
        }
        Self.report("one-changed", changed, asks: model.listRules.asks - asks)
    }
}
