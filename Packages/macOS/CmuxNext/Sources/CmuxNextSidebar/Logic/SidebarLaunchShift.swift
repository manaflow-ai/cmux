public import CoreGraphics
public import Foundation
import os

/// How much the sidebar moved under the person in the first seconds after a launch (Leo, 2026-12-09: "there's also a
/// decent amount of layout shift on the sidebar when it comes back"): every row whose frame changed between two laid-out
/// lists, by cause, and every scroll offset change the person did not make, until `window` seconds after the process
/// started. A relaunch whose first frame is its final layout counts 0. `debug.sidebar_rows` reports it as
/// `launch_shift`, and each change is a signpost (`sidebar.row_frame_changes`) for a trace.
public nonisolated struct SidebarLaunchShift: Hashable, Sendable {
    /// Seconds after the process start that count.
    public static let window: TimeInterval = 5
    /// Rows that kept their place in the order but whose height changed (a second line, a status block or a
    /// progress bar that arrived with the live row).
    public private(set) var heightChanges = 0
    /// Rows that kept their own height but moved: a row above them changed or arrived.
    public private(set) var movedRows = 0
    /// Rows that arrived above a row already on screen (a placeholder, a connecting row, a group opening).
    public private(set) var insertedAbove = 0
    /// Rows that left from above a row still on screen (a group folding, a fold closing).
    public private(set) var removedAbove = 0
    /// Scroll offset changes not made by the person.
    public private(set) var scrollChanges = 0
    /// Lists laid out in the window (with or without a change).
    public private(set) var layouts = 0
    /// Every row frame change: `heightChanges + movedRows`.
    public var rowFrameChanges: Int { heightChanges + movedRows }
    /// Each row key that moved and why, first 64, for a report that names its sources.
    public private(set) var samples: [String] = []

    public init() {}

    /// Counts what changed from `old` to `new` (rows as `(key, y, height)`, top to bottom).
    public mutating func note(old: [(key: String, y: CGFloat, height: CGFloat)], new: [(key: String, y: CGFloat, height: CGFloat)]) {
        layouts += 1
        guard !old.isEmpty else { return }
        let before = Dictionary(old.map { ($0.key, ($0.y, $0.height)) }, uniquingKeysWith: { first, _ in first })
        let after = Set(new.map(\.key))
        // The first row present in both: anything new above it pushed what the person saw.
        let firstKept = new.first { before[$0.key] != nil }
        for row in new {
            guard let (y, height) = before[row.key] else {
                if let firstKept, row.y <= firstKept.y { insertedAbove += 1; sample("insert", row.key) }
                continue
            }
            if abs(row.height - height) > 0.5 { heightChanges += 1; sample("height", row.key, from: height, to: row.height) }
            else if abs(row.y - y) > 0.5 { movedRows += 1; sample("move", row.key, from: y, to: row.y) }
        }
        if let firstKept, let keptY = before[firstKept.key]?.0 {
            for row in old where !after.contains(row.key) && row.y < keptY { removedAbove += 1; sample("remove", row.key) }
        }
    }

    public mutating func noteScroll(from old: CGFloat, to new: CGFloat) {
        guard abs(new - old) > 0.5 else { return }
        scrollChanges += 1
        sample("scroll", "", from: old, to: new)
    }

    private mutating func sample(_ cause: String, _ key: String, from: CGFloat? = nil, to: CGFloat? = nil) {
        Self.signposter.emitEvent("sidebar.row_frame_changes", "\(cause, privacy: .public) \(key, privacy: .public)")
        guard samples.count < 64 else { return }
        samples.append([cause, key, from.map { "\(Double($0))" }, to.map { "\(Double($0))" }].compactMap { $0 }.joined(separator: " "))
    }

    static let signposter = OSSignposter(subsystem: "com.cmuxterm.app.next", category: "sidebar-launch-shift")

    /// The report `debug.sidebar_rows` gives as `launch_shift`.
    public var report: [String: Any] {
        ["row_frame_changes": rowFrameChanges, "height_changes": heightChanges, "moved_rows": movedRows,
         "inserted_above": insertedAbove, "removed_above": removedAbove, "scroll_changes": scrollChanges,
         "layouts": layouts, "window_s": Self.window, "samples": samples]
    }

    /// Seconds since this process started (`sysctl` `KERN_PROC_PID`, as the launch marks read it).
    public static let processStart: Date = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return Date() }
        let start = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000)
    }()

    /// True while a change still counts.
    public static func counts(now: Date = Date()) -> Bool { now.timeIntervalSince(processStart) <= window }
}
