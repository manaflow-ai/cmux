#if DEBUG
import Foundation
#if os(iOS)
import CmuxMobileModel
#endif

/// `CMUX_MOBILE_FAULTS=key=mode,...` (env): faults for the in-action states report
/// (cmuxterm-hq `reports/ios-states`). Read only by mock layers, never changes behavior when unset,
/// and compiled out of every non-DEBUG build.
enum MockFaults {
    static func mode(_ key: String) -> String? {
        let raw = ProcessInfo.processInfo.environment["CMUX_MOBILE_FAULTS"] ?? ""
        for pair in raw.split(separator: ",") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.first.map(String.init) == key { return kv.count > 1 ? String(kv[1]) : "on" }
        }
        return nil
    }

    /// The seconds in a mode such as `slow=4` or `fail:3`: the number after `=` or `:`.
    static func seconds(_ mode: String?) -> Double? {
        guard let mode, let mark = mode.firstIndex(where: { $0 == ":" || $0 == "=" }) else { return nil }
        return Double(mode[mode.index(after: mark)...])
    }

    /// The mode's name without its seconds (`fail:3` is `fail`).
    static func name(_ mode: String?) -> String? {
        mode.map { String($0.split(whereSeparator: { $0 == ":" || $0 == "=" }).first ?? "") }
    }

    /// Never returns, cancelled or not (the loading state stays): a server that never answers. A view's
    /// `.task` cancelled on navigation must not turn the hang into an answer.
    static func hang() async {
        await withUnsafeContinuation { (_: UnsafeContinuation<Void, Never>) in }
    }
}
#endif

#if DEBUG && os(iOS)
/// In-action states report (`sizing.load=hang|fail`): a Mac's terminal sizing policy read that never
/// answers, or answers with the link's error, so Settings → Terminal Size When Shared → a Mac shows its
/// real loading and failed states in mock mode.
@MainActor
final class MockSizingService: TerminalSizingService {
    static let shared = MockSizingService()

    var thisDeviceID: String? { "mock-phone" }

    func hostPolicy(macID: String, surface: Int?) async throws -> HostSizePolicyInfo {
        switch MockFaults.mode("sizing.load") {
        case "hang"?: await MockFaults.hang()
        case "fail"?: throw URLError(.timedOut)
        default: break
        }
        return HostSizePolicyInfo(policy: HostSizePolicy())
    }

    func setHostPolicy(macID: String, policy: HostSizePolicy) async throws -> HostSizePolicy { policy }
}
#endif
