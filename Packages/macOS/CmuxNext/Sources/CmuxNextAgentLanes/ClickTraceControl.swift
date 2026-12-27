public import CmuxNextControl
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextPageContract
import Foundation

/// `input.clicks` on the app control socket (`cmux app clicks [--limit N]`, every build, Release and Nightly too):
/// where each of the person's last presses went in every cmux window (``ClickTrace``), oldest first. Read-only; it records nothing itself.
/// Here, not in the App (code-quality.md SW14); the App's control service registers it (`AppControl`).
public struct ClickTraceControl {
    public init() {}
    public static func method() -> ControlMethod {
        .async(ClickTrace.controlMethod) { call in
            let report = await Self.snapshot(limit: call.params["limit"]?.intValue)
            return Self.encode(report)
        }
    }

    @MainActor private static func snapshot(limit: Int?) -> ClickTrace.Report {
        ClickTrace.report(WindowOverlayHost.clickTraces, limit: limit)
    }

    private nonisolated static func encode(_ value: ClickTrace.Report) -> CmuxNextPageContract.JSONValue {
        (try? JSONCoders.decode(CmuxNextPageContract.JSONValue.self, from: JSONCoders.encode(value))) ?? .null
    }
}
