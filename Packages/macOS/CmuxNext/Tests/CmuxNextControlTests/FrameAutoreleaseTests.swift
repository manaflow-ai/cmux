import CmuxNextWakeups
import Darwin
import Foundation
import QuartzCore
import Testing

/// The main run loop pops its autorelease pool only before it waits. Under steady load (a frame every refresh, main-queue
/// work always pending) it never waits, so what each frame's work autoreleased stayed until it did: a bench app with
/// 1,451 workspaces ended at 19.8 GB virtual. A sidebar row's map autoreleases about 4.8 KB of Foundation objects (JSON
/// writer and reader, data, path strings). Each frame client now runs in its own pool.
///
/// The count: the process footprint over 300 frames whose one client autoreleases about 400 KB each, fired in one turn
/// (no pool of the run loop's in between). It must stay flat, not grow by the 120 MB those frames made.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct FrameAutoreleaseTests {
    @MainActor private final class Link: FrameLink {
        var isPaused = false
        func invalidate() {}
    }

    private static var footprint: UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    /// What one sidebar row's map autoreleases, about: a JSON round trip of a few KB.
    private static func autoreleasingWork() {
        let object = ["rows": (0..<64).map { ["title": "workspace \($0)", "subtitle": String(repeating: "x", count: 32)] }]
        for _ in 0..<100 {
            guard let data = try? JSONSerialization.data(withJSONObject: object) else { continue }
            _ = try? JSONSerialization.jsonObject(with: data)
        }
    }

    @Test func aFrameClientsAutoreleasedObjectsGoWithItsFrame() {
        let scheduler = FrameScheduler.testing { _ in Link() }
        var frames = 0
        let client = FrameClient(owner: "rows", isAnimation: false, on: scheduler) { _ in
            frames += 1
            Self.autoreleasingWork()
            return true
        }
        client.activate()
        var now = CACurrentMediaTime()
        func fire(_ count: Int) {
            for _ in 0..<count {
                now += 1.0 / 120
                scheduler.frameDidFire(timestamp: now, refreshInterval: 1.0 / 120)
            }
        }
        fire(30) // the allocator's pools reach their size
        let before = Self.footprint
        fire(300)
        let grew = (Double(Self.footprint) - Double(before)) / 1_048_576
        print("frame autorelease: 300 frames of a client that autoreleases ~400 KB each, footprint +\(String(format: "%.1f", grew)) MiB")
        #expect(frames == 330)
        #expect(grew < 8, "300 frames grew the process by \(grew) MiB: their autoreleased objects stayed")
        client.deactivate()
    }
}
