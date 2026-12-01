public import Foundation

/// One toast asked for, as the log and `cmux debug toast` read it: who raised it and whether it showed. A
/// background notice with nothing for the person to do is only this record (``CmuxToast/Cause``).
public nonisolated struct CmuxToastNotice: Equatable, Sendable {
    public var at: Date
    public var id: String
    public var kind: String
    public var message: String
    public var detail: String?
    public var cause: CmuxToast.Cause
    public var shown: Bool
    /// Why it did not show: `background`, `quiet` (``CmuxToastRoute/why``) or `closed` (the person closed it a
    /// moment ago, or hid its kind); nil when it showed.
    public var why: String?

    public init(at: Date, id: String, kind: String, message: String, detail: String?, cause: CmuxToast.Cause, shown: Bool,
                why: String? = nil) {
        self.at = at
        self.id = id
        self.kind = kind
        self.message = message
        self.detail = detail
        self.cause = cause
        self.shown = shown
        self.why = why
    }

    /// The record as one JSON object on one line: `{"event":"toast","at":…,"id":…,"kind":…,"cause":…,"shown":…,"why":…,"message":…}`.
    public var jsonLine: String {
        var object: [String: Any] = ["event": "toast", "at": ISO8601DateFormatter().string(from: at), "id": id, "kind": kind,
                                     "cause": cause.rawValue, "shown": shown, "message": message]
        if let detail { object["detail"] = detail }
        if let why { object["why"] = why }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let line = String(data: data, encoding: .utf8) else { return "{\"event\":\"toast\"}" }
        return line
    }
}
