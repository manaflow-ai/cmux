import AppKit
@testable import CmuxNextApp
import CmuxNextCompat
@testable import CmuxNextDaemon
import CmuxNextDesign
@testable import CmuxNextHome
@testable import CmuxNextSettings
import Darwin
import Foundation
import Testing

/// The sidebar look settings (`sidebar.textSize`, `sidebar.density`, `sidebar.groupHeader.background`) are inputs of
/// the composite tokens every surface reads, so one write of them wakes most observers of the window at once. A bench
/// app of 30 workspaces was flat at 1.2 GiB through 90 scenarios and then grew by what all earlier changes had added on
/// each of these writes (+48, +127, +151, +388, +1,503, +2,547, +3,317 MiB) until it died in
/// `ObservationRegistrar.Context.registerTracking`: an observer armed two trackings for one each time a write called its
/// tracking's `onChange` twice (`ObserverRearmOnceTests`), and every one of them stayed in the registrars it read. The
/// observer was the Home sidebar's follow of its header sizes (`HomeSidebarView.followHeaderMetrics`, which reads the
/// sidebar's row tokens): counted on that build, four Home sidebars held 4, 4, 5, 15, 26, 41, 120, 347, 979, 1,032,
/// 3,925, 7,113, 12,980, 23,585, 42,509, 73,312, 95,327 and 214,570 trackings after 18 writes of these settings.
///
/// The window: 30 workspaces with a terminal and a browser tab each, every one visited, and three of every kind of pane
/// content (`TabContent.Kind`: terminals, Chromium and WebKit pages, agent chats, internal pages, the placeholder, the
/// notice, the Chief conversation), and four Home sidebars. Each setting is written 50 times through `SettingsController.set`, as the settings
/// page, the CLI and the palette write it. Counted per write: the observation registrations alive that the window's
/// tasks armed (``CancellableTracking/Count``) and the process's memory footprint. Both must be flat after the first
/// round; doubling per write is 2 to the 150th.
@MainActor @Suite(.serialized, .closesItsWindows)
struct SidebarLookCycleTests {
    private static var footprint: UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    private static let cycles = 50
    /// Registrations a write may leave armed over the count after the first round: observers arm in the turns after
    /// a write, so a few are between a fire and their re-arm when the count is read.
    private static let registrationSlack = 16
    /// Footprint a round of writes may add over the one after the first rounds, in MiB: allocator and layer caches
    /// settling, never a multiple of the window.
    private static let footprintSlack = 96.0

    private static let settings: [(path: [String], values: [String])] = [
        (["sidebar", "textSize"], ["large", "larger", "default"]),
        (["sidebar", "density"], ["expanded", "comfortable", "compact"]),
        (["sidebar", "groupHeader", "background"], ["solid", "card", "auto"]),
    ]

    @Test func fiftyCyclesOfEachLookSettingLeaveRegistrationsAndMemoryFlat() async throws {
        let count = CancellableTracking.Count()
        // The counter is task-local: the window's observers are armed by this task and the tasks it starts.
        try await CancellableTracking.Count.$current.withValue(count) { try await Self.cycle(counting: count) }
    }

    private static func cycle(counting count: CancellableTracking.Count) async throws {
        let bench = try await SpaceSwitchBench(total: 30, panes: true, parked: 30, registered: true)
        defer { bench.close() }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        var shown: [PaneContentFollowsPaneAllKindsTests.Shown] = []
        defer {
            shown.forEach { $0.close() }
            window.close()
        }
        let homes = (0..<4).map { HomeSidebarView(frame: NSRect(x: CGFloat($0) * 300, y: 300, width: 300, height: 600)) }
        homes.forEach { window.contentView?.addSubview($0) }
        for kind in TabContent.Kind.allCases {
            for index in 0..<3 {
                let content = try PaneContentFollowsPaneAllKindsTests.shown(kind)
                content.content.view.frame = NSRect(x: CGFloat(index) * 400, y: 0, width: 400, height: 300)
                window.contentView?.addSubview(content.content.view)
                shown.append(content)
            }
        }
        let directory = FileManager.default.temporaryDirectory.appending(path: "look-cycle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "cmux.json")
        try Data("{}".utf8).write(to: url)
        let controller = SettingsController(writer: TestSettingsWriter(), registry: bench.services.registry, design: DesignSettings.shared,
                                            fileURL: url, managedReader: FixedManagedPreferenceReader(ManagedPreferences()),
                                            managedWatchFiles: [])
        await controller.reload()
        bench.services.settings = controller
        let before = DesignSettings.shared.sidebarSections
        defer { DesignSettings.shared.sidebarSections = before }
        func settle() async {
            for _ in 0..<6 {
                bench.drain()
                window.contentView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                await Task.yield()
            }
        }
        /// One write of each value of every setting.
        func round(_ index: Int) async throws {
            for setting in Self.settings {
                try await controller.set(.string(setting.values[index % setting.values.count]), at: setting.path)
                await settle()
            }
        }
        // The first rounds arm what a first change arms (memos, lazily made views) and fill the caches.
        for index in 0..<3 { try await round(index) }
        let armed = count.live, start = Self.footprint
        var most = armed, lines: [String] = []
        for index in 0..<Self.cycles * 3 {
            try await round(index)
            most = max(most, count.live)
            let grown = (Double(Self.footprint) - Double(start)) / 1_048_576
            if (index + 1).isMultiple(of: 30) {
                lines.append("after \((index + 1) / 3) cycles: \(count.live) registrations, footprint \(String(format: "%+.1f", grown)) MiB")
            }
            // A doubling window is past any bound long before the last cycle: stop while the run still can.
            if count.live > armed + 64 * Self.registrationSlack || grown > 16 * Self.footprintSlack {
                lines.append("stopped after \(index + 1) rounds: \(count.live) registrations, footprint \(String(format: "%+.1f", grown)) MiB")
                break
            }
        }
        let grown = (Double(Self.footprint) - Double(start)) / 1_048_576
        print("look cycles: \(Self.cycles) cycles of \(Self.settings.map { $0.path.joined(separator: ".") }.joined(separator: ", ")); registrations \(armed) after the first rounds, at most \(most), \(count.live) at the end; footprint \(String(format: "%+.1f", grown)) MiB")
        lines.forEach { print("look cycles: \($0)") }
        #expect(most <= armed + Self.registrationSlack, "registrations grew from \(armed) to \(most) over \(Self.cycles) cycles")
        #expect(grown <= Self.footprintSlack, "footprint grew \(grown) MiB over \(Self.cycles) cycles")
    }
}
