package import CmuxNextDaemon
package import CmuxNextTerminal
package import Foundation

/// Ownership operations shared by live, provisional and manually fed surfaces.
@MainActor
package protocol TerminalEntryIO: AnyObject {
    var creatingInput: CreatingTerminalInput? { get }
    var creatingTerminalID: String? { get }
    var awaitsEcho: Bool { get }
    var attachmentDescription: String { get }
    func setVisible(_ visible: Bool)
    func close(handingOffInput: Bool) -> [Data]
}

/// A remote owner that keeps its own VT state and handles terminal queries.
@MainActor
package protocol ManualTerminalSource: AnyObject {
    var attachmentDescription: String { get }
    func setVisible(_ visible: Bool)
    func close()
    func write(_ data: Data)
    func resize(cols: Int, rows: Int)
}

/// Preserve the session's input order and refuse a partial replay. A producer
/// that overflows the buffer must detach and ask its owner for a new snapshot.
@MainActor
package final class ManualTerminalIO: TerminalIO, TerminalEntryIO {
    package nonisolated let events: AsyncStream<TerminalIOEvent>
    package nonisolated let predictsEcho = true
    private let producer: AsyncStream<TerminalIOEvent>.Continuation
    private var source: (any ManualTerminalSource)?

    package init(_ source: (any ManualTerminalSource)?) {
        self.source = source
        (events, producer) = AsyncStream.makeStream(of: TerminalIOEvent.self, bufferingPolicy: .bufferingOldest(256))
        if source == nil {
            producer.yield(.status(.disconnected(.attachFailed, reconnecting: false)))
            producer.finish()
        }
    }

    package func emit(_ event: TerminalIOEvent) -> Bool {
        if case .enqueued = producer.yield(event) { return true }
        producer.finish()
        return false
    }

    package var attachmentDescription: String { source?.attachmentDescription ?? "closed" }
    package var creatingInput: CreatingTerminalInput? { nil }
    package var creatingTerminalID: String? { nil }
    package var awaitsEcho: Bool { false }

    package func setVisible(_ visible: Bool) { source?.setVisible(visible) }

    package func close(handingOffInput: Bool) -> [Data] {
        let owner = source
        source = nil
        owner?.close()
        producer.finish()
        return []
    }

    package nonisolated func write(_ data: Data) async { await deliver(data) }
    private func deliver(_ data: Data) { source?.write(data) }

    package nonisolated func resize(cols: Int, rows: Int, pixelWidth: Int, pixelHeight: Int) async {
        await resize(cols: cols, rows: rows)
    }

    private func resize(cols: Int, rows: Int) {
        source?.resize(cols: cols, rows: rows)
    }
}
