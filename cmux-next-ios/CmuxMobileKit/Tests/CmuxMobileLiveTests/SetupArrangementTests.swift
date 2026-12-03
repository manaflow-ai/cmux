import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// The setup batch's arrangement reads (`list-personal`, 1.9 MB on a Mac with a long history, and
/// the two sidebar documents) come after its list. On a slow link (a TURN relay on cellular,
/// 2026-12-02) the bind waited for all of them: the list never bound in time, its rows stayed
/// last-known and New Workspace stayed gray. The list binds on its own answers now, and the
/// refresh after it takes the arrangement when it lands, never asking for it twice.
@MainActor
@Suite struct SetupArrangementTests {
    @Test(.timeLimit(.minutes(1))) func aSlowArrangementNeitherHoldsTheBindNorIsAskedTwice() async throws {
        let channel = HeldArrangementChannel(workspaces: 3)
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        var drawn: [Int] = []
        sync.onTree = { drawn.append($0.workspaces.count) }
        let bind = Task { await sync.bind(channel, macID: "mac", owner: MockMacLink()) }
        // Bound and drawn while `list-personal` is still unanswered.
        for _ in 0..<500 where !sync.isBound { try await Task.sleep(for: .milliseconds(10)) }
        #expect(sync.isBound, "the bind waited for the arrangement")
        #expect(drawn.first == 3)
        #expect(sync.arrangement?.rows == nil)

        channel.releaseArrangement()
        await bind.value
        let tree = try await sync.listNow()
        #expect(tree.workspaces.count == 3)
        #expect(sync.arrangement?.rows?.map(\.key) == ["ws2", "ws1", "ws0"])
        #expect(channel.personalRequests == 1, "list-personal asked \(channel.personalRequests) times")
        await sync.unbind()
        channel.finish()
    }

    /// A fast Mac: the arrangement comes right behind the list, and the first list drawn is the
    /// settled one, as before.
    @Test(.timeLimit(.minutes(1))) func aPromptArrangementIsInTheFirstList() async throws {
        let channel = HeldArrangementChannel(workspaces: 3)
        channel.releaseArrangement()
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(channel, macID: "mac", owner: MockMacLink())
        #expect(sync.isBound)
        #expect(sync.arrangement?.rows?.map(\.key) == ["ws2", "ws1", "ws0"])
        _ = try await sync.listNow()
        #expect(channel.personalRequests == 1)
        await sync.unbind()
        channel.finish()
    }
}

/// A daemon whose arrangement answers (`list-personal` and the sidebar documents) wait until
/// `releaseArrangement()`, as a large reply behind a slow link does; everything else answers at once.
private final class HeldArrangementChannel: LinkChannel, @unchecked Sendable {
    let id: UInt32 = 1
    private let rows: [String]
    private let keys: [String]
    private let lock = NSLock()
    private var inbox: [Data] = []
    private var waiter: CheckedContinuation<Data?, Never>?
    private var closed = false
    private var released = false
    private var held: [Data] = []
    private var personal = 0

    var personalRequests: Int { lock.withLock { personal } }

    init(workspaces: Int) {
        keys = (0..<workspaces).map { "ws\($0)" }
        rows = (0..<workspaces).map { index in
            #"{"id":\#(index + 1),"key":"ws\#(index)","name":"Workspace \#(index)","screens":[{"id":\#(index + 1),"active":true,"panes":[{"id":\#(index + 1),"tabs":[{"surface":\#(index + 1),"kind":"pty","title":"zsh","cwd":"/Users/leo/projects/repo"}]}]}]}"#
        }
    }

    func send(_ data: Data) async throws {
        for line in data.split(separator: 0x0A) {
            guard let request = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let id = request["id"] as? String else { continue }
            if request["operation"] != nil {
                push(id: id, body: #"{"ok":true,"result":{}}"#, arrangement: true)
                continue
            }
            switch request["cmd"] as? String {
            case "identify":
                push(id: id, body: #"{"ok":true,"data":{"app":"cmux-tui","version":"test","protocol":12,"capabilities":[]}}"#)
            case "list-agents":
                push(id: id, body: #"{"ok":true,"data":{"agents":[]}}"#)
            case "list-workspaces":
                let identity = #""registry_id":"r","generation":"g","workspace_revision":1,"pane_revision":1,"terminal_revision":1"#
                push(id: id, body: #"{"ok":true,"data":{\#(identity),"workspaces":[\#(rows.joined(separator: ","))]}}"#)
            case "list-personal":
                lock.withLock { personal += 1 }
                // The Mac's order: last workspace first.
                let order = keys.reversed().enumerated().map { index, key in
                    #"{"session_id":"s","workspace_key":"\#(key)","index":\#(index)}"#
                }
                push(id: id, body: #"{"ok":true,"data":{"workspaces":[\#(order.joined(separator: ","))]}}"#, arrangement: true)
            default:
                push(id: id, body: #"{"ok":true,"data":{}}"#)
            }
        }
    }

    func releaseArrangement() {
        let lines: [Data] = lock.withLock {
            released = true
            defer { held = [] }
            return held
        }
        for line in lines { deliver(line) }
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

    /// Replies keep the daemon's order: once one is held, every later one waits behind it.
    private func push(id: String, body: String, arrangement: Bool = false) {
        let data = Data(("{\"id\":\"\(id)\"," + String(body.dropFirst()) + "\n").utf8)
        let hold = lock.withLock { () -> Bool in
            guard !released, arrangement || !held.isEmpty else { return false }
            held.append(data)
            return true
        }
        if !hold { deliver(data) }
    }

    private func deliver(_ data: Data) {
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
