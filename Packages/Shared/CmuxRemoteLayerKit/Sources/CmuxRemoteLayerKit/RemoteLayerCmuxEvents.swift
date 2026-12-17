import Darwin
import Foundation

extension RemoteLayerCmux {
    /// cmux's change events, as they happen: a workspace opened, a tab's title changed, an agent's status moved.
    ///
    /// Each element is one event object: `type` is `event`, `name` and `category` say what happened, `seq` counts up,
    /// and `payload` holds the details. `categories` narrows the stream to those categories; empty takes all the
    /// app's level may see. The events are this cmux's own (what `cmux events` prints) and are as stable as that is.
    ///
    /// The stream ends by throwing a ``CmuxError``: `helper_access` or `unavailable` at once when the app may not
    /// reach cmux, cmux's own code when it refuses the stream, and `closed` when cmux hangs up, which it does when the
    /// app's access is taken away. Cancelling the task that reads the stream closes the connection. A reader far
    /// behind loses the oldest of more than 1,024 waiting events: `seq` shows the gap.
    ///
    /// ```swift
    /// for try await event in helper.cmux.events(["workspace"]) {
    ///     print(event["name"].stringValue ?? "", event["payload"])
    /// }
    /// ```
    public func events(_ categories: [String] = []) -> AsyncThrowingStream<CmuxJSON, any Error> {
        let path: String
        do {
            path = try controlSocketPath()
        } catch {
            return AsyncThrowingStream(CmuxJSON.self) { continuation in continuation.finish(throwing: error) }
        }
        return RemoteLayerCmuxTransport.events(socket: path, categories: categories)
    }
}

extension RemoteLayerCmuxTransport {
    /// The most events kept for a reader that has not taken them yet.
    static let maxWaitingEvents = 1024

    /// `events.stream` on a connection of its own, read on a thread of its own until cmux hangs up or the stream's
    /// reader goes away. cmux's first frame, the acknowledgement (`type: ack`), is not an event and is left out.
    static func events(socket path: String, categories: [String]) -> AsyncThrowingStream<CmuxJSON, any Error> {
        AsyncThrowingStream(CmuxJSON.self, bufferingPolicy: .bufferingNewest(maxWaitingEvents)) { continuation in
            let interrupt = Interrupt()
            // The reader went away (its task was cancelled, or it stopped iterating): the blocked read ends.
            continuation.onTermination = { _ in interrupt.interrupt() }
            let thread = Thread {
                continuation.finish(throwing: stream(socket: path, categories: categories, interrupt: interrupt) { _ = continuation.yield($0) })
            }
            thread.name = "cmux.remote-layer.events"
            thread.start()
        }
    }

    /// Reads the stream until it ends, handing each event to `yield`; returns why it ended.
    private static func stream(socket path: String, categories: [String], interrupt: Interrupt, yield: (CmuxJSON) -> Void) -> any Error {
        let fd: Int32
        do {
            fd = try connect(to: path)
        } catch {
            return error
        }
        interrupt.attach(fd)
        defer {
            interrupt.detach()
            Darwin.close(fd)
        }
        do {
            var params: [String: CmuxJSON] = ["include_heartbeats": .bool(false)]
            if !categories.isEmpty { params["categories"] = .array(categories.map { CmuxJSON.string($0) }) }
            try send(fd, id: 1, method: "events.stream", params: params)
            var reader = LineReader(fd: fd)
            var first = true
            while let line = try reader.next() {
                if let refusal = failure(in: line, replyExpected: false) { return refusal }
                guard let frame = CmuxJSON(json: line) else { continue }
                let acknowledgement = first && frame["type"].stringValue == "ack"
                first = false
                if !acknowledgement { yield(frame) }
            }
        } catch {
            return error
        }
        return CmuxError(code: "closed", message: "cmux closed the event stream")
    }
}
