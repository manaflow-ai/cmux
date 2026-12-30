import Foundation

extension LineTransport {
    func takeWaiter(id: UInt64?, linesWrittenBeforeRead: UInt64?) -> (UInt64, Waiter)? {
        state.withLock { state in
            let id = id ?? state.order.first
            guard let id, let waiter = state.pending.removeValue(forKey: id) else { return nil }
            state.order.removeAll { $0 == id }
            let sentAt = state.eventCountAtSend.removeValue(forKey: id)
            return (state.barrier(linesWrittenBeforeRead: linesWrittenBeforeRead, sentAt: sentAt), waiter)
        }
    }

    func resolveOkReply(_ okReply: LineTransportReplyScanner.OkReply, line: Data) {
        guard let (barrier, waiter) = takeWaiter(id: okReply.id, linesWrittenBeforeRead: okReply.linesWrittenBeforeRead) else { return }
        if case .reply(_, let slot) = waiter { slot.resolve(.success(Response(line: line, eventBarrier: barrier))) }
    }

    /// Routing fields of a raw protocol line or a `cmux.protocol/2`
    /// response. Resource responses carry the request id as a decimal
    /// string and a structured `error` object `{code, message, details,
    /// retryable}`, kept whole for the caller.
    struct Envelope: Decodable {
        var id: UInt64?
        var ok: Bool?
        var event: String?
        var error: String?
        var errorCode: String?
        /// `stream_item` or `stream_end` of a `cmux.protocol/2` stream.
        var type: String?
        var streamID: String?
        var errorDetails: JSONValue?
        var retryable: Bool?
        /// The lines the daemon had written on this connection when the command read its state
        /// (`data.lines_written_before_read`, `list-workspaces`): the reply's barrier (#32408).
        var linesWrittenBeforeRead: UInt64?

        enum CodingKeys: String, CodingKey {
            case id, ok, event, error, type, reason, retryable, data
            case errorCode = "error_code"
            case streamID = "stream_id"
            case errorDetails = "error_details"
        }

        private struct ReadBarrier: Decodable {
            var lines: UInt64?
            enum CodingKeys: String, CodingKey { case lines = "lines_written_before_read" }
        }

        private struct ResourceError: Decodable {
            var code: String?
            var message: String?
            var details: JSONValue?
            var retryable: JSONValue?
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            if let number = try? c.decodeIfPresent(UInt64.self, forKey: .id) {
                id = number
            } else if let text = try? c.decodeIfPresent(String.self, forKey: .id) {
                id = UInt64(text, radix: 10)
            }
            ok = try? c.decodeIfPresent(Bool.self, forKey: .ok)
            if ok == true { linesWrittenBeforeRead = (try? c.decodeIfPresent(ReadBarrier.self, forKey: .data))?.flatMap(\.lines) }
            (event, streamID) = (try? c.decodeIfPresent(String.self, forKey: .event), try? c.decodeIfPresent(String.self, forKey: .streamID))
            type = try? c.decodeIfPresent(String.self, forKey: .type)
            errorCode = try? c.decodeIfPresent(String.self, forKey: .errorCode)
            if let text = try? c.decodeIfPresent(String.self, forKey: .error) {
                error = text
                // A raw conversation reject carries its stable `reason` and
                // `retryable` next to `error_code` (home.md section 2,
                // home-cloud-proxy.md section 6); `details` holds the reason.
                if let reason = try? c.decodeIfPresent(String.self, forKey: .reason) {
                    errorDetails = .object(["reason": .string(reason)])
                } else if let data = try? c.decodeIfPresent(JSONValue.self, forKey: .data), case .object = data {
                    // A typed refusal's facts (`agent_session.needs_keyed_start`, cx-0w0jj).
                    errorDetails = data
                } else if let details = try? c.decodeIfPresent(JSONValue.self, forKey: .errorDetails) {
                    // An `fs.*` refusal's facts (`fs.revision_mismatch` names the `current` revision).
                    errorDetails = details
                }
                retryable = try? c.decodeIfPresent(Bool.self, forKey: .retryable)
            } else if let structured = try? c.decodeIfPresent(ResourceError.self, forKey: .error) {
                error = structured.message ?? structured.code
                errorCode = errorCode ?? structured.code
                (errorDetails, retryable) = (structured.details, structured.retryable?.boolValue)
            }
        }
    }
}
