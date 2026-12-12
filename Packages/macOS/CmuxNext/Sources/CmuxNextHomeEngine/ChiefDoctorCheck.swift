package import CmuxNextSettings

/// The Chief card's check of a harness it switches to (`cmux.chief.backend.doctor`): the doctor's
/// report, read by the card as its `ok` (webviews `parseDoctor`).
///
/// The doctor speaks ACP to the profile's own command. Codex's `codex app-server` speaks its own
/// protocol, which acpmux runs through its in-process bridge, so the doctor failed Codex every time
/// ("unknown variant `session/new`", reason `harness_protocol_mismatch`) and the card reverted
/// every switch to Codex. That one failure leaves the verdict to acpmux's own probe of the harness
/// (its `_acpmux/harnesses` profile): no `probeError` and not `unavailable` passes.
package nonisolated struct ChiefDoctorCheck {
    package nonisolated init() {}
    /// Whether `report` lets a Chief switch to the harness whose catalog entry is `profile`.
    package static func passed(_ report: JSONValue, profile: JSONValue?) -> Bool {
        if report["ok"]?.boolValue == true { return true }
        let failed = (report["steps"]?.arrayValue ?? []).filter { $0["ok"]?.boolValue == false }
        guard failed.count == 1, failed[0]["reason"]?.stringValue == "harness_protocol_mismatch",
              let profile else { return false }
        let set = { (key: String) in profile[key].map { $0 != .null && $0 != .bool(false) } ?? false }
        return !set("probeError") && !set("unavailable")
    }

    /// `report` with ``passed(_:profile:)``'s verdict as its `ok`; the steps stay as the doctor wrote them.
    package static func report(_ report: JSONValue, profile: JSONValue?) -> JSONValue {
        guard report["ok"]?.boolValue != true, passed(report, profile: profile),
              var fields = report.objectValue else { return report }
        fields["ok"] = .bool(true)
        return .object(fields)
    }
}
