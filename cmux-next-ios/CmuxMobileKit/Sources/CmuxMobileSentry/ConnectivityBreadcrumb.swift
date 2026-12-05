public import CmuxConnectivityTelemetry
public import CmuxSentryReporting
import Foundation

/// Turns a kept connectivity record into the breadcrumb a crash shows ("the link dropped, then it
/// crashed"), in fixed vocabulary only.
///
/// Everyone's breadcrumb holds the record's `area.name`, its outcome, its codes, numbers and flags
/// (the record's field keys and codes are re-checked here, so a record that was not built through
/// ``ConnectivityEvent/Value/safeCode(_:)`` still cannot carry a sentence). The cmux team's records
/// carry their free-text fields and detail, as the record does (they are scrubbed and cut to
/// ``MobileSentryEventGate/maxDetailLength``); everyone's never have any.
public enum ConnectivityBreadcrumb {
    /// The most fields one breadcrumb carries.
    public static let maxFields = 24

    /// The breadcrumb for `record`, or nil when its `area.name` is not a fixed word (the record is dropped).
    public static func make(from record: ConnectivityRecord) -> MobileBreadcrumb? {
        guard ConnectivityEvent.Value.isSafeKey(record.name) else { return nil }
        var data: [String: String] = [:]
        for (key, value) in record.fields.sorted(by: { $0.key < $1.key }) {
            guard data.count < maxFields, ConnectivityEvent.Value.isSafeKey(key) else { continue }
            switch value {
            case .code(let code):
                data[key] = checkedCode(code)
            case .number(let number):
                data[key] = format(number)
            case .flag(let flag):
                data[key] = flag ? "true" : "false"
            case .text(let text):
                if record.audience == .team { data[key] = clipped(text) }
            }
        }
        if record.audience == .team, let detail = record.detail, !detail.isEmpty {
            data["detail"] = clipped(detail)
        }
        if record.sampleRate > 1 { data["sample_rate"] = String(record.sampleRate) }
        if record.droppedBefore > 0 { data["dropped_before"] = String(record.droppedBefore) }
        return MobileBreadcrumb(
            level: record.outcome == .failure ? .error : .info,
            message: "\(record.area.rawValue).\(record.name) \(record.outcome.rawValue)",
            data: data,
            timestamp: record.date
        )
    }

    /// A code that is one short snake_case word, else `other` (``ConnectivityEvent/Value/safeCode(_:)``).
    private static func checkedCode(_ raw: String) -> String {
        if case .code(let code) = ConnectivityEvent.Value.safeCode(raw) { return code }
        return "other"
    }

    private static func format(_ number: Double) -> String {
        guard number.isFinite else { return "0" }
        return number.rounded() == number && abs(number) < 1e15 ? String(Int64(number)) : String(number)
    }

    private static func clipped(_ text: String) -> String {
        String(text.prefix(MobileSentryEventGate.maxDetailLength))
    }
}
