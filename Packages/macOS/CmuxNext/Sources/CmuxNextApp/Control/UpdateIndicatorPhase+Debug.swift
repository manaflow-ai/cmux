import CmuxNextControl
import CmuxNextSettings
import CmuxNextUpdater

/// `debug.update_indicator {phase, version?, progress?, bytes?, total?, note?}` (DEBUG): a
/// fixed update phase for screenshots. A note shows after a check from the
/// palette; `phase: "live"` (or none) follows the updater again.
extension UpdateIndicatorPhase {
    init?(debugParams params: [String: JSONValue]) {
        switch params["phase"]?.stringValue {
        case "hidden": self = .hidden
        case "checking": self = .checking
        case "downloading":
            // `bytes` and `total` show the byte counts; `progress` alone a bare fraction.
            if let bytes = params["bytes"]?.doubleValue {
                self = .downloading(.downloading(received: UInt64(max(0, bytes)), expected: params["total"]?.doubleValue.map { UInt64(max(0, $0)) }))
            } else {
                self = .downloading(UpdateTransfer(stage: .downloading, fraction: params["progress"]?.doubleValue))
            }
        case "starting_download": self = .downloading(.starting)
        case "preparing": self = .downloading(.preparing(params["progress"]?.doubleValue))
        case "available": self = .available(version: params["version"]?.stringValue)
        case "ready": self = .ready(version: params["version"]?.stringValue)
        case "installing": self = .installing
        case "note": self = .note(UpdateNote(debugParams: params))
        default: return nil
        }
    }
}

extension UpdateNote {
    /// `{note: "up_to_date" | "newer_than_latest" | "check_failed" | "found" | "requires_newer_macos",
    /// version?, required?}`; `error: true` is check_failed.
    init(debugParams params: [String: JSONValue]) {
        if params["error"]?.boolValue == true {
            self = .checkFailed
            return
        }
        switch params["note"]?.stringValue {
        case "check_failed": self = .checkFailed
        case "newer_than_latest":
            self = .newerThanLatest(latestVersion: params["version"]?.stringValue)
        case "found": self = .found(version: params["version"]?.stringValue ?? "1.99.0")
        case "requires_newer_macos":
            self = .needsNewerMacOS(version: params["version"]?.stringValue ?? "1.99.0", required: params["required"]?.stringValue ?? "27.0")
        default: self = .upToDate
        }
    }
}
