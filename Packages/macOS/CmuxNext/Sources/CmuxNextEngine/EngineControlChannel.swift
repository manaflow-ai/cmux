import CmuxNextCompat
import Foundation

/// One message the engine wrote on its control descriptor (fd 5): one JSON object per line,
/// `{"version":1,"type":"serverReady"}` first.
nonisolated struct EngineControlMessage: Sendable, Equatable {
    /// The message's `type` (`serverReady`, `requestDesktopUpdate`, ...); empty when it has none.
    let type: String
    /// The listeners of a `networkListeners` message, nil for any other message.
    let networkListeners: EngineNetworkListeners?

    static let serverReady = "serverReady"
    static let networkListenersType = "networkListeners"

    /// The message in `line`, nil for a line that is not a JSON object.
    init?(line: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return nil }
        type = object["type"] as? String ?? ""
        networkListeners = type == Self.networkListenersType ? EngineNetworkListeners(object: object) : nil
    }
}

/// Reads the engine's control descriptor as it arrives and splits it into messages. It reads until
/// the engine closes its end (its exit), so the engine never waits on a full pipe, even for the
/// messages the app does not act on.
nonisolated enum EngineControlChannel {
    /// The longest control line kept; a longer one is dropped whole (a control message is small).
    static let lineLimit = 1 << 20

    /// The messages on `handle` until end of file, and a stop for an owner that goes away first.
    static func messages(from handle: FileHandle) -> (messages: AsyncStream<EngineControlMessage>, stop: @Sendable () -> Void) {
        let (chunks, stopChunks) = handle.readyChunks()
        let (messages, continuation) = AsyncStream<EngineControlMessage>.makeStream(bufferingPolicy: .bufferingNewest(64))
        // task-owner: ends with the chunk stream (end of file or stop); onTermination cancels it
        let reader = Task {
            var pending = Data()
            var dropping = false
            for await chunk in chunks {
                pending.append(chunk)
                while let newline = pending.firstIndex(of: 0x0A) {
                    let line = pending[pending.startIndex..<newline]
                    pending.removeSubrange(pending.startIndex...newline)
                    if dropping { dropping = false; continue }
                    if let message = EngineControlMessage(line: Data(line)) { continuation.yield(message) }
                }
                if pending.count > lineLimit {
                    pending.removeAll(keepingCapacity: false)
                    dropping = true
                }
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in
            reader.cancel()
            stopChunks()
        }
        return (messages, { continuation.finish() })
    }
}
