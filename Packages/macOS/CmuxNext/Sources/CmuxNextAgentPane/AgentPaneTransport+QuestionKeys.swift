import Darwin
import Foundation
import CmuxNextPageContract
import CmuxNextPages

extension AgentPaneTransport {
    struct CapturedQuestionKeyReply {
        let connection: Int
        let target: PageQuestionKeyTarget
    }

    /// Record the capture before admission or any DOM-redemption await. The socket's inbox may
    /// be dropped on overflow, so it cannot be the only owner of the card's pending request.
    @discardableResult
    func beginQuestionKeyReply(connection: Int, requestID: String, target: PageQuestionKeyTarget) -> Bool {
        capturedQuestionKeyReplies[requestID] = CapturedQuestionKeyReply(connection: connection, target: target)
        guard connection == current, let socket, !socket.isClosed else {
            rejectQuestionKeyReply(connection: connection, requestID: requestID, target: target,
                                   error: connection == current ? .closed : .staleConnection)
            return false
        }
        if let announcement = questionKeyAnnouncement(requestID: requestID, target: target) {
            // Admission failures can precede the next socket flush. Deliver the announcement
            // now so no stale queued copy can recreate an already-refused promise afterward.
            deliver?(AgentPaneTransportEvent(connection: connection, frames: [announcement], closed: nil)) {}
        }
        return true
    }

    /// The announcement precedes the send, so even an immediate daemon refusal reaches the
    /// card's adopted promise. Admission and close failures use the host delivery path below.
    func submitQuestionKeyReply(connection: Int, requestID: String, target: PageQuestionKeyTarget, frame: String) {
        if capturedQuestionKeyReplies[requestID] == nil,
           !beginQuestionKeyReply(connection: connection, requestID: requestID, target: target) { return }
        guard connection == current, let socket, !socket.isClosed else {
            rejectQuestionKeyReply(connection: connection, requestID: requestID, target: target,
                                   error: connection == current ? .closed : .staleConnection)
            return
        }
        submit(connection: connection, frames: [frame]) { [weak self] error in
            guard let self, let error, self.capturedQuestionKeyReplies[requestID] != nil else { return }
            self.rejectQuestionKeyReply(connection: connection, requestID: requestID, target: target, error: error)
        }
    }

    /// Bypass the dead socket, not the page bridge. A paired announcement/error can be displayed
    /// by its card even after BridgeSocket has removed the closed connection. It never sends ACP.
    func rejectQuestionKeyReply(connection: Int, requestID: String, target: PageQuestionKeyTarget,
                                error: AgentPaneTransportError = .gestureRequired) {
        capturedQuestionKeyReplies.removeValue(forKey: requestID)
        let frames = questionKeyRefusal(requestID: requestID, target: target, error: error)
        deliver?(AgentPaneTransportEvent(connection: connection, frames: frames, closed: nil)) {}
    }

    func failQuestionKeyReplies(connection: Int, error: AgentPaneTransportError) {
        let frames = takeQuestionKeyRefusals(connection: connection, error: error)
        guard !frames.isEmpty else { return }
        deliver?(AgentPaneTransportEvent(connection: connection, frames: frames, closed: nil)) {}
    }

    func takeQuestionKeyRefusals(connection: Int, error: AgentPaneTransportError) -> [String] {
        let captured = capturedQuestionKeyReplies.filter { $0.value.connection == connection }
        var frames: [String] = []
        for (requestID, reply) in captured {
            capturedQuestionKeyReplies.removeValue(forKey: requestID)
            frames += questionKeyRefusal(requestID: requestID, target: reply.target, error: error)
        }
        return frames
    }

    /// Answers already in a close batch win over the synthetic close error. Retire each request
    /// once; a later send completion cannot create a second promise for the same captured Return.
    func finishQuestionKeyReplies(frames: [String]) {
        guard !capturedQuestionKeyReplies.isEmpty else { return }
        for text in frames where mayMatchPendingQuestionKey(text, keys: capturedQuestionKeyReplies.keys) {
            guard case .object(let frame) = try? JSONValue.parse(Data(text.utf8)),
                  frame["method"] == nil, frame["result"] != nil || frame["error"] != nil,
                  let requestID = frame["id"]?.stringValue else { continue }
            if capturedQuestionKeyReplies.removeValue(forKey: requestID) != nil, capturedQuestionKeyReplies.isEmpty { return }
        }
    }

    private func questionKeyAnnouncement(requestID: String, target: PageQuestionKeyTarget) -> String? {
        AcpmuxRequestIds.encode(["jsonrpc": "2.0", "method": "_cmux/question_key_request", "params": [
            "id": requestID, "sessionId": target.sessionID, "permissionId": target.permissionID,
        ]])
    }

    private func questionKeyRefusal(requestID: String, target: PageQuestionKeyTarget,
                                    error: AgentPaneTransportError) -> [String] {
        guard let announcement = questionKeyAnnouncement(requestID: requestID, target: target),
              let rawID = AcpmuxPaneMethods.rawID(requestID) else { return [] }
        return [announcement, AcpmuxPaneMethods.refusal(requestID: rawID, error: error,
                                                       method: "_acpmux/permission_respond")]
    }
}

private nonisolated func utf8Contains(_ haystack: String, _ needle: String) -> Bool {
    var h = haystack
    var n = needle
    return h.withUTF8 { hb in
        n.withUTF8 { nb in
            guard !nb.isEmpty, hb.count >= nb.count else { return nb.isEmpty }
            return memmem(hb.baseAddress, hb.count, nb.baseAddress, nb.count) != nil
        }
    }
}

/// Fast UTF-8 byte pre-check that skips JSON parsing for streaming notification frames that cannot
/// reference any pending question-key request ID (falling back on `\u` or escapable keys).
private nonisolated func mayMatchPendingQuestionKey(
    _ text: String,
    keys: some Collection<String>
) -> Bool {
    utf8Contains(text, "\\u") || keys.contains {
        $0.utf8.contains { $0 < 0x20 || $0 == 0x22 || $0 == 0x2F || $0 == 0x5C } || utf8Contains(text, $0)
    }
}
