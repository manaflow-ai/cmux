import CmuxNextBridge
import CmuxNextDaemon

// Attach state machine transitions into the journal (byte counts only).
extension InputJournal {
    /// Focus transitions between full-state checkpoints of one window.
    nonisolated static let checkpointInterval = 64

    /// A `TerminalAttachDriver` observer that journals every reduction of
    /// `surface`'s attach machine. Runs on the driver's threads.
    nonisolated static func attachObserver<Link>(surface: String) -> TerminalAttachDriver<Link>.Observer {
        { event, machine in
            let journal = InputJournal.shared
            guard journal.isEnabled else { return }
            var record = InputJournalEntry.Attach(surface: surface, event: "", phase: machine.phase.journalName,
                                                  droppedBytes: machine.droppedInputBytes)
            switch event {
            case .start: record.event = "start"
            case .opened(let ref, let attempt): (record.event, record.link, record.attempt) = ("opened", Self.linkID(ref.link), attempt)
            case .openFailed, .openRefused:
                (record.event, record.attempt) = (event.openEnd?.name ?? "", event.openEnd?.attempt)
            case .replayDelivered(let ref): (record.event, record.link) = ("replay", Self.linkID(ref.link))
            case .sustained(let ref): (record.event, record.link) = ("sustained", Self.linkID(ref.link))
            case .input(let data): (record.event, record.bytes) = ("input", data.count)
            case .resize(let report):
                record.event = "resize:\(report.grid.cols)x\(report.grid.rows)"
                if let cells = report.cellPixels { record.event += "@\(cells.width)x\(cells.height)" }
            case .visibility(let visible): record.event = visible ? "visible" : "hidden"
            case .focused: record.event = "focused"
            case .takeOver(let setLatest): record.event = setLatest ? "takeOver:latest" : "takeOver"
            case .gridAnnounced(let ref, let size): (record.event, record.link) = ("grid:\(size.cols)x\(size.rows)", Self.linkID(ref.link))
            case .ownership(let ref, let ownership): (record.event, record.link) = ("ownership:\(ownership.rawValue)", Self.linkID(ref.link))
            case .ended(let ref, let reason):
                (record.event, record.link) = ("ended:\(reason == .overflow ? "overflow" : "other")", Self.linkID(ref.link))
            case .reconnect: record.event = "reconnect"
            case .processExited: record.event = "processExited"
            case .processRevived: record.event = "processRevived"
            case .close: record.event = "close"
            }
            journal.append(window: nil, .attach(record))
        }
    }

    private nonisolated static func linkID(_ link: AnyObject) -> Int { ObjectIdentifier(link).hashValue }
}
