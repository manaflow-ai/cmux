#if DEBUG
import Foundation

/// `CMUX_MOBILE_FAULTS=key=mode,...` (env): faults for the in-action states report
/// (cmuxterm-hq `reports/ios-states`, `InActionChiefCaptureUITests`). Read only by the DEBUG mock
/// Chief and the mock branches of the Chief models; unset, nothing changes.
///
/// Keys here: `chief.history=hang|slow=N`, `chief.connect=hang`, `chief.reply=unreachable|busy|signin|other`,
/// `chief.live=running`, `chief.engine=ok|hang|busy`, `chief.engineSet=fail`, `chief.slash=hang|fail|empty`,
/// `chief.mac=NAME`, `home.reload=hang|slow=N`, `home.open=hang`.
enum MockFaults {
    static func mode(_ key: String) -> String? {
        let raw = ProcessInfo.processInfo.environment["CMUX_MOBILE_FAULTS"] ?? ""
        for pair in raw.split(separator: ",") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.first.map(String.init) == key { return kv.count > 1 ? String(kv[1]) : "on" }
        }
        return nil
    }

    /// `slow=N`: N seconds; nil for any other mode.
    static func slowSeconds(_ key: String) -> Double? {
        guard let mode = mode(key), mode.hasPrefix("slow=") else { return nil }
        return Double(mode.dropFirst(5))
    }

    /// `hang`: never returns until the task is cancelled. `slow=N`: N seconds. Else returns at once.
    static func wait(_ key: String) async {
        if mode(key) == "hang" {
            while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
        } else if let seconds = slowSeconds(key) {
            try? await Task.sleep(for: .seconds(seconds))
        }
    }
}
#endif
