#if DEBUG
import Foundation
import os

/// A Debug compile only: the switch file of Debug Settings > Dev Knobs' Slow Disk and Disk Full knobs
/// (cmux-config `dev_knobs.rs`, the `cmux_fault::disk` line: `slow-fsync <ms>`, `enospc`, `edquot`, or no
/// file for a healthy disk). An acpmux this app starts gets the path as `ACPMUX_TEST_DISK_FAULT_FILE`
/// (``AcpmuxDaemonLauncher/spawnEnvironment(_:inherited:)``) and its store reads the line before each
/// write and sync (acpmux `store/disk_fault.rs`), so a knob flips the disk with no restart. An acpmux
/// started before the path was set, or by another app, does not read it. NIGHTLY and Release have none.
public nonisolated enum AcpmuxDevDiskFault {
    public static let environmentKey = "ACPMUX_TEST_DISK_FAULT_FILE"
    private static let path = OSAllocatedUnfairLock<String?>(initialState: nil)

    /// The switch file's path, set once at launch by the dev knobs; nil before.
    public static var switchFile: String? {
        get { path.withLock { $0 } }
        set { path.withLock { $0 = newValue } }
    }
}
#endif
