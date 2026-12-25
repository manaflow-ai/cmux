import CmuxRemoteLayerWire
import Dispatch

extension RemoteLayerCmux {
    /// Asks cmux to show the person its card for `access`, and returns the level in effect once they answered.
    ///
    /// It only asks. The level changes when cmux says so; a declined or unanswered request leaves it as it was, and
    /// the app cannot give itself one. It returns at once, with ``access``, when the app already has that much, when
    /// the helper is disconnected, or with an older cmux. Narrowing is not asked for this way.
    ///
    /// cmux answers every request: granted, declined, left unanswered, or refused without a card (an app the person
    /// has not added, one in Preview, one whose Info.plist does not state the level). An older cmux skips the message:
    /// the call then returns ``access`` as it is when the helper disconnects, or after about three minutes (the longest cmux
    /// leaves a card up), whichever comes first. It also returns as soon as cmux gives the app that much another way.
    @discardableResult
    public func requestAccess(_ access: Access) async -> Access {
        let wanted = access
        guard isAvailable, let send, wanted > self.access else { return self.access }
        nextRequest += 1
        let id = nextRequest
        let timeout = requestTimeout
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Access, Never>) in
                requests[id] = Request(wanted: wanted, continuation: continuation)
                send(.accessRequest(.init(id: id, access: wanted)))
                // No answer (a cmux that does not know the message): the wait ends on its own.
                DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in self?.finishRequest(id) }
            }
        } onCancel: {
            DispatchQueue.main.async { [weak self] in self?.finishRequest(id) }
        }
    }

    /// One ``requestAccess(_:)`` waiting for cmux.
    struct Request {
        var wanted: Access
        var continuation: CheckedContinuation<Access, Never>
    }

    /// Ends the wait of request `id`, if it still waits, with the level in effect now.
    func finishRequest(_ id: Int) {
        requests.removeValue(forKey: id)?.continuation.resume(returning: access)
    }

    /// cmux said something: the request it answers, and every request the level now satisfies, are done.
    func finishRequests(answered: Int?) {
        if let answered { finishRequest(answered) }
        for (id, request) in requests where request.wanted <= access { finishRequest(id) }
    }

    /// The connection closed: nothing will answer.
    func finishAllRequests() {
        for id in Array(requests.keys) { finishRequest(id) }
    }
}
