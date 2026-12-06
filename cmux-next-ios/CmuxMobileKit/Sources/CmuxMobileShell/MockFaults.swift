import Foundation

#if DEBUG
/// `CMUX_MOBILE_FAULTS=key=mode,...` (env): faults for the in-action states report.
enum MockFaults {
    static func mode(_ key: String) -> String? {
        let raw = ProcessInfo.processInfo.environment["CMUX_MOBILE_FAULTS"] ?? ""
        for pair in raw.split(separator: ",") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.first.map(String.init) == key { return kv.count > 1 ? String(kv[1]) : "on" }
        }
        return nil
    }
}
#endif
