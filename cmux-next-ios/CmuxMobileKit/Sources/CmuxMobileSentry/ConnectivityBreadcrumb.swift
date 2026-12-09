public import CmuxConnectivityTelemetry
public import CmuxSentryReporting
import Foundation

extension ConnectivityRecord {
    /// The most fields one breadcrumb carries.
    public static let maxBreadcrumbFields = 24

    /// The breadcrumb a crash shows for this record ("the link dropped, then it crashed"), in fixed vocabulary
    /// only, or nil when its name is not a fixed word (the record is dropped).
    ///
    /// Everyone's breadcrumb holds the record's `area.name`, its outcome, its codes, numbers and flags
    /// (the record's field keys and codes are re-checked here, so a record that was not built through
    /// ``ConnectivityEvent/Value/safeCode(_:)`` still cannot carry a sentence). The cmux team's records
    /// carry their free-text fields and detail, as the record does (they are scrubbed and cut to
    /// ``MobileSentryEventGate/maxDetailLength``); everyone's never have any.
    public var breadcrumb: MobileBreadcrumb? {
        guard ConnectivityEvent.Value.isSafeKey(name) else { return nil }
        var data: [String: String] = [:]
        for (key, value) in fields.sorted(by: { $0.key < $1.key }) {
            guard data.count < Self.maxBreadcrumbFields, ConnectivityEvent.Value.isSafeKey(key) else { continue }
            switch value {
            case .code(let code):
                data[key] = Self.checkedCode(code)
            case .number(let number):
                data[key] = Self.format(number)
            case .flag(let flag):
                data[key] = flag ? "true" : "false"
            case .text(let text):
                if audience == .team { data[key] = Self.clipped(text) }
            }
        }
        if audience == .team, let detail = detail, !detail.isEmpty {
            data["detail"] = Self.clipped(detail)
        }
        if sampleRate > 1 { data["sample_rate"] = String(sampleRate) }
        if droppedBefore > 0 { data["dropped_before"] = String(droppedBefore) }
        return MobileBreadcrumb(
            level: outcome == .failure ? .error : .info,
            message: "\(area.rawValue).\(name) \(outcome.rawValue)",
            data: data,
            timestamp: date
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
