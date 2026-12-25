public import CmuxNextControl
import CmuxNextDesign
import CmuxNextSettings
import Foundation
import CmuxNextCompat

/// `input.clicks` on the app control socket (`cmux app clicks [--limit N]`, every build, Release and Nightly too):
/// where each of the person's last presses went in every cmux window (``ClickTrace``), oldest first. Read-only; it records nothing itself.
/// Here, not in the App (code-quality.md SW14); the App's control service registers it (`AppControl`).
public struct ClickTraceControl {
    public init() {}
    public static func method() -> ControlMethod {
        .mainActor(ClickTrace.controlMethod) { call in
            let report = ClickTrace.report(WindowOverlayHost.clickTraces, limit: call.params["limit"]?.intValue)
            let json = try? JSONCoders.decode(CmuxNextSettings.JSONValue.self, from: JSONCoders.encode(report))
            return .value(json ?? .null)
        }
    }
}
