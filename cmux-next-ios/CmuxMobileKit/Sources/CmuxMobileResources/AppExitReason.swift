import CmuxTelemetryUplink
import Foundation

/// Why a run of the app ended: the `reason` vocabulary of the `app_exit` catalog
/// (cmux-next-ios/contract/telemetry/app_exit.json).
public enum AppExitReason: String, Sendable, CaseIterable {
    /// `applicationWillTerminate` ran: the app was ended with its chance to say so.
    case clean
    /// Reserved for the crash reporter (Sentry owns crashes); nothing here emits it.
    case crash
    case watchdog
    case memoryLimit = "memory_limit"
    /// Killed under system memory pressure while in the background.
    case jetsam
    case backgroundTimeout = "background_timeout"
    case badAccess = "bad_access"
    case illegalInstruction = "illegal_instruction"
    case abnormal
    /// The sentinel found the last run ended with no `clean` mark. iOS kills a suspended app for
    /// memory (and the person swipes it away) with no signal, so this is expected, not a crash.
    case unknownUnclean = "unknown_unclean"
    case osUpdate = "os_update"
    case appUpdate = "app_update"
    case cpuLimit = "cpu_limit"
    case lockedFile = "locked_file"

    /// The `app_exit` field value.
    var field: TelemetryRecord.Field { .code(rawValue) }
}

/// One of MetricKit's exit counters (`MXForegroundExitData`, `MXBackgroundExitData`), by the name
/// of its `cumulative…ExitCount` property, so the table below is testable without MetricKit.
public enum MetricKitExitKind: String, Sendable, CaseIterable {
    case normal
    case memoryResourceLimit
    case cpuResourceLimit
    case memoryPressure
    case badAccess
    case abnormal
    case illegalInstruction
    case appWatchdog
    case suspendedWithLockedFile
    case backgroundTaskAssertionTimeout

    /// The catalog reason this counter reports as.
    public var reason: AppExitReason {
        switch self {
        case .normal: .clean
        case .memoryResourceLimit: .memoryLimit
        case .cpuResourceLimit: .cpuLimit
        case .memoryPressure: .jetsam
        case .badAccess: .badAccess
        case .abnormal: .abnormal
        case .illegalInstruction: .illegalInstruction
        case .appWatchdog: .watchdog
        case .suspendedWithLockedFile: .lockedFile
        case .backgroundTaskAssertionTimeout: .backgroundTimeout
        }
    }
}
