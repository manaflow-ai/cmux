import AppKit
package import Foundation
import CmuxNextWakeups

@MainActor protocol StudioSink: AnyObject {
    @discardableResult func send(_ message: StudioMessage) -> Bool
}

extension StudioBridge: StudioSink {}

// The host sends a libghostty rendering of an unused, already-running
// shell. Only this window gets the receipt. No cloud write is possible
// until a matching, durable binding arrives on the device stream.
struct StudioWarmFrame {
    let work: String
    let tab: String
    let receipt: String
    let template: String
    let expires: Double
    let bytes: Data

    init?(_ packet: [String: Any]) {
        func valid(_ key: String) -> String? {
            guard let s = packet[key] as? String, s.utf8.count == 32,
                  s.utf8.allSatisfy({ (97...102).contains($0) || (48...57).contains($0) })
            else { return nil }
            return s
        }
        guard let work = valid("work"), let tab = valid("tab"), let receipt = valid("id"),
              let expiry = packet["expires"] as? NSNumber,
              let data = packet["data"] as? String, data.utf8.count <= 512 * 1024,
              let frame = Data(base64Encoded: data), !frame.isEmpty else { return nil }
        self.work = work
        self.tab = tab
        self.receipt = receipt
        self.template = packet["state"] as? String ?? ""
        self.expires = expiry.doubleValue
        self.bytes = frame
    }
}

/// A native Ghostty manual-IO surface. The Go host owns PTY responses and
/// replay. Each view has an immutable workspace/tab pair, even when Cmd-N
/// arrives while a different shell is still attaching.
@MainActor
package final class StudioTerminal {
    /// The adapter owns the bounded Ghostty event stream. Returning false
    /// forces an explicit reattach instead of showing a screen with missing bytes.
    package enum Event: Equatable {
        case replay(Data)
        case output(Data)
        case presentationFence(UInt64)
        case starting, connected, offline, failed, displaced, exited
    }

    package var emit: ((Event) -> Bool)?
    package var hasPresented: ((UInt64, Bool) -> Bool)?
    package var onClose: (() -> Void)?
    private let timer = DemandTimer(owner: "workspaceDevice.prompt")
    private var lagged = false

    private func send(_ event: Event) {
        guard !lagged, emit?(event) != true else { return }
        lagged = true
        if case .live = state { bridge?.send(["op": "detach", "tab": tab, "work": work]) }
        timer.cancel()
        state = .displaced
        withheld = withheld || !pending.isEmpty
        pending.removeAll()
        frame.removeAll()
        onLag?()
    }

    var onLag: (() -> Void)?

    let work: String
    let tab: String
    let template: String
    private weak var bridge: (any StudioSink)?
    private var cols = 100
    private var rows = 30
    private var pending = Data()
    private var frame = Data()
    private var expectedReceipt: String?
    private(set) var presentationToken: UInt64?
    private(set) var confirmed = false
    private(set) var mismatched = false

    private func markPrompt() {
        if let presentationToken { send(.presentationFence(presentationToken)) }
    }
    private var withheld = false

    func takeInputWarning() -> Bool {
        defer { withheld = false }
        return withheld
    }
    private var firstKeyTime: Double = 0
    private var lastSize: (Int, Int)?
    private(set) var state = State.offline
    enum State: Equatable {
        case offline
        case primed(String)
        case connecting(String)
        case live
        case displaced
        case closed
    }

    init(work: String, tab: String, template: String, bridge: any StudioSink) {
        self.work = work
        self.tab = tab
        self.template = template
        self.bridge = bridge
    }

    /// Decode only the actual unused shell's frame. A hidden surface can
    /// neither claim the host nor send input or perform a resize.
    func prime(_ offer: StudioWarmFrame) {
        guard state == .offline, offer.work == work, offer.tab == tab, offer.template == template else { return }
        state = .primed(offer.receipt)
        send(.replay(offer.bytes))
    }

    func attach(start: Double, columns: Int?, lines: Int?, prepared: StudioWarmFrame?,
                presentationToken: UInt64?) -> Double? {
        guard !lagged else { return nil }
        let rendered: Bool
        if case .primed(let receipt) = state {
            guard receipt == prepared?.receipt else { return nil }
            rendered = true
        } else {
            guard state == .offline || state == .displaced else { return nil }
            rendered = false
        }
        firstKeyTime = start
        self.presentationToken = presentationToken
        confirmed = false
        mismatched = false
        let request = UUID().uuidString
        state = .connecting(request)
        if let columns, let lines { setSize(columns, lines) }
        frame.removeAll()
        lastSize = (cols, rows)
        send(.starting)
        expectedReceipt = nil
        var enqueueTime: Double?
        if let prepared, prepared.tab == tab, prepared.work == work, prepared.template == template,
           prepared.expires > Date().timeIntervalSince1970 * 1000 + 1000 {
            expectedReceipt = prepared.receipt
            if !rendered { send(.replay(prepared.bytes)) }
            markPrompt()
            if start > 0 { enqueueTime = Date().timeIntervalSince1970 * 1000 - start }
        }
        // Slow starts get a single in-terminal status line. The actual replay
        // replaces it, so this cannot enter PTY input or shell history.
        timer.cancel()
        guard !lagged else { return nil }
        if start > 0 { tick(request) }
        bridge?.send(["op":"terminal","tab":tab,"work":work,"request":request,
                      "template":template,"cols":cols,"rows":rows])
        return enqueueTime
    }

    private func tick(_ request: String) {
        timer.schedule(after: .milliseconds(100)) { @MainActor [weak self] in
            guard let self, state == .connecting(request), firstKeyTime > 0 else { return }
            let seconds = max(0, Date().timeIntervalSince1970 - firstKeyTime / 1000)
            let label = String(format: "Opening cloud workspace · %.1f s", seconds)
            if cols > label.count {
                let status = "\u{1b}[2K\u{1b}[2m\(label)\u{1b}[0m"
                let line = expectedReceipt == nil ? "\r" + status : "\u{1b}7\u{1b}[1;1H" + status + "\u{1b}8"
                send(.output(Data(line.utf8)))
            }
            tick(request)
        }
    }

    func bind(_ channel: StudioBridge) { bridge = channel }

    func lostConnection() {
        guard state != .closed, state != .displaced else { return }
        state = .offline
        timer.cancel()
        expectedReceipt = nil
        withheld = withheld || !pending.isEmpty
        pending.removeAll()
        frame.removeAll()
        send(.offline)
    }

    package func close() {
        defer {
            onClose?()
            onClose = nil
            emit = nil
            hasPresented = nil
        }
        guard state != .closed else { return }
        if case .connecting(let id) = state {
            bridge?.send(["op":"cancelClaim","work":work,"tab":tab,"id":id])
        } else if state == .live {
            bridge?.send(["op":"detach","tab":tab,"work":work])
        }
        timer.cancel()
        state = .closed
        pending.removeAll()
    }

    private func setSize(_ columns: Int, _ lines: Int) {
        guard columns >= 2, lines >= 2 else { return }
        cols = min(columns,500)
        rows = min(lines,250)
    }

    package func resize(cols: Int, rows: Int) {
        setSize(cols,rows)
        sendSize()
    }

    package func setVisible(_ visible: Bool) {
        if visible { sendSize() }
    }

    package var attachmentDescription: String {
        switch state {
        case .offline: "offline"
        case .primed: "prepared"
        case .connecting: "attaching"
        case .live: "live"
        case .displaced: "taken"
        case .closed: "closed"
        }
    }

    private func sendSize() {
        guard state == .live, lastSize?.0 != cols || lastSize?.1 != rows else { return }
        lastSize = (cols,rows)
        bridge?.send(["op":"resize","tab":tab,"work":work,"cols":cols,"rows":rows])
    }

    package func write(_ data: Data) {
        switch state {
        case .connecting:
            guard pending.count + data.count <= 1024 * 1024 else { NSSound.beep(); return }
            pending.append(data)
        case .live:
            sendInput(data)
        default:
            if !data.isEmpty { NSSound.beep() }
        }
    }

    private func sendInput(_ data: Data) {
        var begin = data.startIndex
        while begin < data.endIndex {
            let end = min(data.endIndex,begin + 32768)
            guard bridge?.send(["op": "input", "tab": tab, "work": work, "data": data[begin..<end].base64EncodedString()]) == true else {
                withheld = true
                return
            }
            begin = end
        }
    }

    private func replayFailed() -> Double? {
        timer.cancel()
        withheld = withheld || !pending.isEmpty
        pending.removeAll()
        frame.removeAll()
        state = .displaced
        send(.failed)
        onLag?()
        return nil
    }

    /// Measure the first prompt boundary reported by libghostty on the host.
    /// Reconnects, program output and merely starting a PTY cannot qualify.
    func consume(_ event: [String: Any]) -> Double? {
        guard event["work"] as? String == work, event["tab"] as? String == tab, !lagged, state != .closed else { return nil }
        let bytes = (event["data"] as? String).flatMap { Data(base64Encoded: $0) } ?? Data()
        switch event["type"] as? String {
        case "replayPart":
            guard case .connecting(let request) = state, event["request"] == nil || event["request"] as? String == request else { return nil }
            guard bytes.count <= (16 << 20) - frame.count else { return replayFailed() }
            frame.append(bytes)
        case "replay":
            guard case .connecting(let request) = state, request == event["request"] as? String else { return nil }
            timer.cancel()
            guard bytes.count <= (16 << 20) - frame.count else { return replayFailed() }
            state = .live
            frame.append(bytes)
            // The matching receipt identifies this exact PTY and its unused
            // stock prompt. Its canonical VT frame starts by clearing the
            // screen. Keep the surface and keyboard focus through the resize.
            // Reattachments and a replacement PTY still need a fresh surface.
            let same = expectedReceipt != nil && event["id"] as? String == expectedReceipt
            mismatched = expectedReceipt != nil && !same
            if same && event["ready"] as? Bool == true && !frame.isEmpty {
                send(.output(frame))
            } else {
                send(.replay(frame))
            }
            frame = Data()
            guard !lagged else { return nil }
            send(.connected)
            guard !lagged else { return nil }
            sendSize()
            if mismatched {
                withheld = !pending.isEmpty
            } else {
                sendInput(pending)
            }
            if same && event["ready"] as? Bool == true { confirmed = true }
            expectedReceipt = nil
            pending = Data()
        case "output":
            if state == .live { send(.output(bytes)) }
        case "error":
            if case .connecting(let request) = state, request == event["request"] as? String {
                timer.cancel()
                state = .displaced
                withheld = !pending.isEmpty
                pending = Data()
                send(.failed)
            }
        case "detached":
            state = .displaced
            timer.cancel()
            withheld = withheld || !pending.isEmpty
            pending = Data()
            send(.displaced)
        case "exit":
            timer.cancel()
            withheld = withheld || !pending.isEmpty
            pending = Data()
            state = .closed
            send(.exited)
        default: break
        }
        guard state == .live, event["ready"] as? Bool == true, firstKeyTime > 0 else { return nil }
        if !confirmed && !mismatched {
            markPrompt()
            confirmed = true
        }
        let elapsed = Date().timeIntervalSince1970 * 1000 - firstKeyTime
        firstKeyTime = 0
        guard elapsed >= 0 else { return nil }
        if let name = event["created"] as? String, !name.isEmpty, name.utf8.count <= 48,
           name.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }) {
            let duration = elapsed < 1000 ? "\(Int(elapsed.rounded())) ms" : String(format: "%.2f s", elapsed/1000)
            let text = "Created cloud workspace \(name) · Ready in \(duration)"
            if text.count < cols {
                let update = "\u{1b}7\u{1b}[1;1H\u{1b}[2K\u{1b}[2m\(text)\u{1b}[0m\u{1b}8"
                send(.output(Data(update.utf8)))
            }
        }
        return elapsed
    }
}
