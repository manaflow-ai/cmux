import CmuxSurfaceLatency
import CmuxTelemetryUplink
import Foundation

/// One daemon request as the session timeline times it: asked (queued behind the channel's writes), written,
/// first reply byte, done.
struct TimelineRequest {
    var op: String?
    var began: ContinuousClock.Instant
    var sent: ContinuousClock.Instant?
    var firstByte: ContinuousClock.Instant?
    var bytesOut = 0
}

/// A request faster than this that worked is a high-volume event (``SessionTimeline/Volume/high``).
private let quickRequest: Duration = .milliseconds(250)

extension DaemonClient {
    /// The channel's words (`mac`, `trace`, `service`), when it has them.
    private var timelineTags: [String: TimelineWord] { (channel as? any TimelineTagged)?.timelineCodes ?? [:] }

    /// The conversation requests the session timeline names beyond the `rpc` catalog (whose
    /// `other` hid which Chief request answered 2.7 MB and timed out, 2026-12-11). Looked up only
    /// while the timeline is on, so the `rpc` surface every account reports gets no new op.
    static let timelineOps: [String: String] = [
        "conversation-snapshot": "daemon_conversation_snapshot",
        "conversation-history": "daemon_conversation_history",
        "conversation-thread": "daemon_conversation_thread",
        "conversation-attachment-read": "daemon_attachment_read",
        "conversation-attachment-upload": "daemon_attachment_upload",
        "conversation-op": "daemon_conversation_op",
        "conversation-inbox-op": "daemon_conversation_inbox_op",
        "conversation-typing": "daemon_conversation_typing",
    ]

    /// What the timeline calls a `cmd` request whose `rpc` op is `op`.
    static func timelineOp(_ op: String?, cmd: String) -> String? {
        op == RPCCatalog.other ? timelineOps[cmd] ?? op : op
    }

    func timelineBegin(_ id: String, op: String?, cmd: String) {
        guard SessionTimeline.shared.isOn else { return }
        timelineRequests[id] = TimelineRequest(op: Self.timelineOp(op, cmd: cmd), began: .now)
    }

    func timelineSent(_ ids: [String], bytes: Int) {
        guard !timelineRequests.isEmpty else { return }
        let now = ContinuousClock.now
        for id in ids where timelineRequests[id] != nil {
            timelineRequests[id]?.sent = now
            timelineRequests[id]?.bytesOut = bytes / max(ids.count, 1)
        }
    }

    /// Reply bytes arrived: the daemon answers a channel's requests in order, so they are the oldest
    /// written request's first byte if it has none yet.
    func timelineFirstByte() {
        guard !timelineRequests.isEmpty else { return }
        let waiting = timelineRequests.filter { $0.value.sent != nil && $0.value.firstByte == nil }
        guard let oldest = waiting.min(by: { $0.value.began < $1.value.began }) else { return }
        timelineRequests[oldest.key]?.firstByte = .now
    }

    func timelineEnd(_ id: String, ok: Bool, bytes: Int) {
        guard let request = timelineRequests.removeValue(forKey: id) else { return }
        emit(request, name: "done", ok: ok, bytes: bytes, error: nil)
    }

    func timelineEnd(_ id: String, error: any Error) {
        guard let request = timelineRequests.removeValue(forKey: id) else { return }
        emit(request, name: "failed", ok: false, bytes: 0, error: error)
    }

    func timelineEndAll(_ error: any Error) {
        guard !timelineRequests.isEmpty else { return }
        let all = timelineRequests
        timelineRequests.removeAll()
        for (_, request) in all { emit(request, name: "failed", ok: false, bytes: 0, error: error) }
    }

    private func emit(_ request: TimelineRequest, name: TimelineWord, ok: Bool, bytes: Int, error: (any Error)?) {
        let now = ContinuousClock.now
        let total = now - request.began
        var codes = timelineTags
        codes["op"] = request.op.map(TimelineWord.id) ?? "other"
        if let error {
            codes["error_code"] = (error as? LinkError).map { TimelineWord.id($0.code) } ?? (error is CancellationError ? "cancelled" : "other")
        }
        var numbers: [String: Double] = ["ms": total.timelineMs, "bytes": Double(bytes), "bytes_out": Double(request.bytesOut)]
        if let sent = request.sent {
            numbers["queued_ms"] = (sent - request.began).timelineMs
            if let first = request.firstByte, first >= sent { numbers["first_byte_ms"] = (first - sent).timelineMs }
        }
        SessionTimeline.shared.emit(.request, name, codes: codes, numbers: numbers, flags: ["ok": ok],
                                    volume: ok && total < quickRequest ? .high : .normal)
    }
}
