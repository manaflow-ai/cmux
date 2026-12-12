import CmuxMobileTransport
import Foundation

/// Each Mac's `list-workspaces` pace, and what its lists hold, shared by its daemon channels: a Mac that
/// answers at once, after a while, never, or when the test releases it. Counts the lists each Mac was asked.
final class ListPace: @unchecked Sendable {
    enum Pace: Sendable {
        case now
        case after(Duration)
        case never
        /// Held until ``release(_:all:failing:)``.
        case held
        /// The Mac refuses the list at once (`ok: false`).
        case fails
    }

    private let lock = NSLock()
    private var paces: [String: Pace] = [:]
    private var requests: [String: Int] = [:]
    private var answered: [String: Int] = [:]
    private var pulled: Set<String> = []
    /// Each held list's answer: its list, or with `true` the Mac's refusal.
    private var holding: [String: [@Sendable (Bool) -> Void]] = [:]

    func set(_ pace: Pace, for mac: String) { lock.withLock { paces[mac] = pace } }
    func pace(_ mac: String) -> Pace { lock.withLock { paces[mac] ?? .now } }
    /// The `list-workspaces` requests `mac` received.
    func lists(_ mac: String) -> Int { lock.withLock { requests[mac] ?? 0 } }
    /// Its lists answered.
    func answers(_ mac: String) -> Int { lock.withLock { answered[mac] ?? 0 } }
    /// Its lists held now.
    func held(_ mac: String) -> Int { lock.withLock { holding[mac]?.count ?? 0 } }
    /// From here `mac`'s lists hold one more workspace, "<mac> pulled": the rows a pull brings.
    func pull(_ mac: String) { lock.withLock { _ = pulled.insert(mac) } }

    /// Answers the oldest held list of `mac` (every one with `all`); `failing`: the Mac refuses it.
    func release(_ mac: String, all: Bool = false, failing: Bool = false) {
        let replies: [@Sendable (Bool) -> Void] = lock.withLock {
            guard var held = holding[mac], !held.isEmpty else { return [] }
            if all {
                holding[mac] = []
                return held
            }
            let first = held.removeFirst()
            holding[mac] = held
            return [first]
        }
        for reply in replies { reply(failing) }
    }

    fileprivate func asked(_ mac: String) -> (pace: Pace, body: String) {
        lock.withLock {
            requests[mac, default: 0] += 1
            return (paces[mac] ?? .now, Self.list(mac, pulled: pulled.contains(mac)))
        }
    }

    fileprivate func hold(_ mac: String, _ reply: @escaping @Sendable (Bool) -> Void) {
        lock.withLock { holding[mac, default: []].append(reply) }
    }

    fileprivate func noteAnswer(_ mac: String) { lock.withLock { answered[mac, default: 0] += 1 } }

    private static func list(_ mac: String, pulled: Bool) -> String {
        var rows = [row(id: 1, key: "ws-\(mac)", name: mac)]
        if pulled { rows.append(row(id: 2, key: "ws-\(mac)-pulled", name: "\(mac) pulled")) }
        return #"{"ok":true,"data":{"workspaces":[\#(rows.joined(separator: ","))]}}"#
    }

    private static func row(id: Int, key: String, name: String) -> String {
        #"{"id":\#(id),"key":"\#(key)","name":"\#(name)","screens":[{"id":\#(id),"active":true,"active_pane":\#(id),"panes":[{"id":\#(id),"active_tab":0,"tabs":[{"surface":\#(id),"kind":"pty","title":"zsh"}]}]}]}"#
    }
}

/// A Mac's cmux-tui daemon on a `daemon` channel whose `list-workspaces` answers at its Mac's ``ListPace``.
final class PacedDaemonChannel: LinkChannel, @unchecked Sendable {
    let id: UInt32 = 1
    private let mac: String
    private let pace: ListPace
    private let lock = NSLock()
    private var inbox: [Data] = []
    private var waiter: CheckedContinuation<Data?, Never>?
    private var closed = false

    init(mac: String, pace: ListPace) {
        self.mac = mac
        self.pace = pace
    }

    func send(_ data: Data) async throws {
        for line in data.split(separator: 0x0A) {
            guard let request = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let id = request["id"] as? String else { continue }
            if request["operation"] != nil {
                push(id: id, body: #"{"ok":true,"result":{}}"#)
                continue
            }
            switch request["cmd"] as? String {
            case "identify":
                push(id: id, body: #"{"ok":true,"data":{"app":"cmux-tui","version":"test","protocol":12,"capabilities":[]}}"#)
            case "list-agents":
                push(id: id, body: #"{"ok":true,"data":{"agents":[]}}"#)
            case "list-workspaces":
                let (paced, body) = pace.asked(mac)
                let mac = mac, pace = pace
                let answer: @Sendable (Bool) -> Void = { [weak self] refused in
                    pace.noteAnswer(mac)
                    self?.push(id: id, body: refused ? Self.refusal : body)
                }
                switch paced {
                case .now: answer(false)
                case .after(let delay):
                    Task {
                        try? await Task.sleep(for: delay) // test: the Mac's list takes `delay` to answer
                        answer(false)
                    }
                case .never: break
                case .held: pace.hold(mac, answer)
                case .fails: answer(true)
                }
            default:
                push(id: id, body: #"{"ok":true,"data":{}}"#)
            }
        }
    }

    func receive() async throws -> Data? {
        await withCheckedContinuation { continuation in
            lock.withLock {
                if !inbox.isEmpty { continuation.resume(returning: inbox.removeFirst()) }
                else if closed { continuation.resume(returning: nil) }
                else { waiter = continuation }
            }
        }
    }

    func close(code: String, reason: String) async { finish() }

    func finish() {
        lock.withLock {
            closed = true
            waiter?.resume(returning: nil)
            waiter = nil
        }
    }

    private static let refusal = #"{"ok":false,"error":"the Mac could not list its workspaces"}"#

    private func push(id: String, body: String) {
        let data = Data(("{\"id\":\"\(id)\"," + String(body.dropFirst()) + "\n").utf8)
        lock.withLock {
            guard !closed else { return }
            if let waiter {
                self.waiter = nil
                waiter.resume(returning: data)
            } else {
                inbox.append(data)
            }
        }
    }
}

/// Dials a link per Mac whose `daemon` channel is a ``PacedDaemonChannel``; every other service answers nothing.
final class PacedListDialer: MacLinkDialer, @unchecked Sendable {
    let pace = ListPace()

    func dial(_ endpoint: LinkEndpoint, transport: CmuxMobileTransport.TransportKind, accessToken: String) async throws -> any MacLink {
        PacedListLink(mac: endpoint.macDeviceID, pace: pace, transport: transport)
    }
}

final class PacedListLink: MacLink, @unchecked Sendable {
    let transport: TransportKind
    let states: AsyncStream<LinkState>
    private let continuation: AsyncStream<LinkState>.Continuation
    private let mac: String
    private let pace: ListPace
    /// Every other service: a mock link that answers nothing.
    private let quiet: MockMacLink
    private let lock = NSLock()
    private var channels: [PacedDaemonChannel] = []

    init(mac: String, pace: ListPace, transport: TransportKind) {
        self.mac = mac
        self.pace = pace
        self.transport = transport
        quiet = MockMacLink(transport: transport) { _, _ in [] }
        (states, continuation) = AsyncStream.makeStream()
        continuation.yield(.connected(transport, .direct, rttMillis: 12))
    }

    func openChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
        guard service == "daemon" else { return try await quiet.openChannel(service: service, args: args) }
        let channel = PacedDaemonChannel(mac: mac, pace: pace)
        lock.withLock { channels.append(channel) }
        return channel
    }

    func ping() async throws -> UInt32 { 12 }

    var connectedPath: LinkPathKind? { .direct }

    func close() async {
        continuation.yield(.disconnected(reason: "closed"))
        continuation.finish()
        for channel in lock.withLock({ channels }) { channel.finish() }
    }
}
