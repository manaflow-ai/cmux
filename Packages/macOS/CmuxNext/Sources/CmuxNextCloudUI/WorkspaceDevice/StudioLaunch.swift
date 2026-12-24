import AppKit
import CmuxNextWakeups

/// Timing starts at the command's event. Keep simultaneous launches separate:
/// a later key must never get credit for an earlier terminal's prompt.
@MainActor
final class StudioLaunch {
    struct Gesture {
        let token: UInt64
        let wall: Double
        let began: TimeInterval
    }

    private struct Pending {
        let gesture: Gesture
        weak var terminal: StudioTerminal?
        let split: Bool
        let prepared: Bool
        var shown: Double?
        var acknowledged: Double?

        var waitsForFrame: Bool {
            shown == nil && (prepared || acknowledged != nil)
        }
    }

    private var next: UInt64 = 0
    private var pending: [UInt64: Pending] = [:]
    private let deadline = DemandTimer(owner: "workspaceDevice.acknowledgement")
    private lazy var frames = FrameClient(owner: "workspaceDevice.promptPresentation", isAnimation: false,
                                          receivesStallTicks: false, on: .app) { [weak self] _ in
        self?.sample() ?? false
    }
    var emit: ((String, Double) -> Void)?

    func begin(timestamp: Double?) -> Gesture {
        next &+= 1
        let now = ProcessInfo.processInfo.systemUptime
        let began = timestamp ?? NSApp?.currentEvent.flatMap { event in
            event.type == .keyDown || event.type == .leftMouseDown || event.type == .leftMouseUp ? event.timestamp : nil
        } ?? now
        return Gesture(token: next, wall: (Date().timeIntervalSince1970 - max(0, now - began)) * 1000, began: began)
    }

    func observe(_ gesture: Gesture, terminal: StudioTerminal, split: Bool, prepared: Bool) {
        if pending.count >= 64, let oldest = pending.keys.min() { end(oldest, failure: "terminalInterrupted") }
        pending[gesture.token] = Pending(gesture: gesture, terminal: terminal, split: split, prepared: prepared)
        checkDeadline()
        if prepared { frames.activate() }
    }

    private func checkDeadline() {
        guard let first = pending.values.map(\.gesture.began).min() else {
            deadline.cancel()
            frames.deactivate()
            return
        }
        let seconds = max(0.01, first + 30 - ProcessInfo.processInfo.systemUptime)
        deadline.scheduleIfIdle(after: .seconds(seconds)) { @MainActor [weak self] in
            guard let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            for (id, sample) in pending where now - sample.gesture.began >= 30 {
                end(id, failure: "terminalTimeout")
            }
            checkDeadline()
        }
    }

    func stop() {
        for id in pending.keys { end(id, failure: "terminalInterrupted") }
    }

    func dismiss(_ terminal: StudioTerminal) {
        guard let id = terminal.presentationToken, pending[id]?.terminal === terminal else { return }
        end(id, failure: "terminalInterrupted")
    }

    func didReceive(_ terminal: StudioTerminal) {
        guard let id = terminal.presentationToken, var sample = pending[id], sample.terminal === terminal else { return }
        if terminal.mismatched { return end(id, failure: "terminalReceiptChanged") }
        switch terminal.state {
        case .offline, .primed, .closed, .displaced: return end(id, failure: "terminalInterrupted")
        case .connecting, .live: break
        }
        guard terminal.confirmed, sample.acknowledged == nil else { return }
        sample.acknowledged = elapsed(sample.gesture)
        pending[id] = sample
        if sample.shown != nil { end(id) }
        else { frames.activate() }
    }

    private func elapsed(_ g: Gesture) -> Double {
        (ProcessInfo.processInfo.systemUptime - g.began) * 1000
    }

    private func sample() -> Bool {
        for (id, var sample) in pending where sample.waitsForFrame {
            guard let terminal = sample.terminal, terminal.presentationToken == id else {
                end(id, failure: "terminalInterrupted")
                continue
            }
            guard terminal.hasPresented?(id, !sample.split) == true else { continue }
            sample.shown = elapsed(sample.gesture)
            pending[id] = sample
            if sample.acknowledged != nil { end(id) }
        }
        return pending.values.contains(where: \.waitsForFrame)
    }

    private func end(_ id: UInt64, failure: String? = nil) {
        guard let sample = pending.removeValue(forKey: id) else { return }
        if pending.isEmpty {
            deadline.cancel()
            frames.deactivate()
        }
        if let failure {
            emit?(failure, elapsed(sample.gesture))
        } else if let shown = sample.shown, let ack = sample.acknowledged {
            let prefix = sample.split ? "split" : "terminal"
            emit?(prefix + (sample.prepared ? "PreparedShown" : "ColdShown"), shown)
            emit?(prefix + "Usable", max(shown, ack))
        }
    }
}
