import Foundation
import Testing
@testable import CmuxMobileLive

/// What a `list-workspaces` page costs in memory while it is read: its line and the rows parsed from
/// it, at each page size the phone may ask for (`ListPageSizer`), and the rows of a whole list held
/// while the pages come. Printed as LIST-PAGE-MEMORY lines (the process's `phys_footprint`, which
/// jetsam counts); the page is a transient, so a 1 MiB page must stay a small part of the app's budget.
@Suite(.serialized) struct ListPageMemoryTests {
    static func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }

    /// A slim row about the size the daemon sends (1 KB: a workspace, a screen, a pane, two tabs).
    static func row(_ index: Int) -> [String: Any] {
        func tab(_ n: Int) -> [String: Any] {
            ["id": "tab_\(index)_\(n)", "kind": "terminal", "title": "zsh: ~/Development/project-\(index)",
             "surface": index * 10 + n, "cwd": "/Users/someone/Development/project-\(index)", "size": [80, 24],
             "agent": ["state": "idle", "updated_at": 1_796_000_000 + index]]
        }
        return ["id": "ws_\(String(index, radix: 16))aaaaaaaaaaaaaaaaaaaa", "index": index, "key": UUID().uuidString,
                "title": "Workspace \(index): a task an agent works on", "short_id": "w\(index)",
                "screens": [["id": "scr_\(index)", "index": 0, "active": true,
                             "panes": [["id": "pane_\(index)", "active_tab": 0, "tabs": [tab(0), tab(1)]]]]]]
    }

    static func page(bytes: Int, from start: Int) -> (Data, Int) {
        var rows: [[String: Any]] = []
        var size = 0
        while size < bytes {
            let next = row(start + rows.count)
            size += (try? JSONSerialization.data(withJSONObject: next).count) ?? 1024
            rows.append(next)
        }
        let line = try! JSONSerialization.data(withJSONObject: ["id": "m7", "ok": true,
                                                                 "data": ["workspaces": rows, "total": 3500, "next": start + rows.count]])
        return (line, rows.count)
    }

    @Test func aPageHeldWhileItIsReadStaysSmall() {
        for kib in [64, 256, 1024] {
            let (line, count) = Self.page(bytes: kib * 1024, from: 0)
            let before = Self.footprint()
            let parsed = WorkspaceSync.Page(line)
            let after = Self.footprint()
            #expect(parsed?.workspaces.count == count)
            let grew = max(0, after - before)
            print("LIST-PAGE-MEMORY page \(kib) KiB: \(count) rows, line \(line.count) bytes, parsed rows +\(grew / 1024) KiB footprint, line and rows \((line.count + grew) / 1024) KiB")
            // A 1 MiB page and its rows: well under 32 MiB.
            #expect(line.count + grew < 32 * 1024 * 1024)
        }
    }

    @Test func theRowsOfAWholeListHeldWhilePagesCome() {
        for total in [1500, 2500, 3500] {
            let before = Self.footprint()
            var rows: [[String: Any]] = []
            while rows.count < total {
                let (line, _) = Self.page(bytes: 256 * 1024, from: rows.count)
                rows += WorkspaceSync.Page(line)?.workspaces ?? []
            }
            let grew = max(0, Self.footprint() - before)
            print("LIST-PAGE-MEMORY whole list \(total) rows: +\(grew / (1024 * 1024)) MiB footprint held as parsed rows (the same for any page size)")
            #expect(rows.count >= total)
        }
    }
}
