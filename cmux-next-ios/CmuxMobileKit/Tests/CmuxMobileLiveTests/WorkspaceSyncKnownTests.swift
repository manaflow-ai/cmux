import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// The phone's workspace list sends what it holds as `known`
/// (`list-workspaces-known-v1`, hq#10926), so a list of a tree it already has
/// costs the daemon's small `unchanged` answer instead of the whole tree, and an
/// older daemon (whose Mac lane refuses a field it does not know) never gets it.
@MainActor
@Suite struct WorkspaceSyncKnownTests {
    /// test: `bind`/`prepare` read two process-wide words, `WorkspaceSync.heldKnown[macID]` and
    /// `setupSendsKnown`, that every test bound to a Mac in this process writes, and Swift Testing
    /// runs suites at once: with one shared "mac" the first `known` sent was whichever test held
    /// that Mac last (cmux#68439's ios fast verdict, run 46319844443: `knownSent.first` not `{}`,
    /// `unchangedReplies` off). A Mac of this test's own holds nothing until this test lists it.
    let macID = "mac-known-\(UUID().uuidString)"

    /// The phone's lists at 1,000 workspaces: after the first whole tree with a
    /// revision, each list of the same tree is answered `unchanged` and keeps it.
    @Test func aListOfTheHeldTreeIsAnsweredUnchanged() async throws {
        // Its own Mac: `WorkspaceSync.heldKnown` is per process and keyed by Mac, so a test that
        // listed "mac" in parallel made this setup list send that tree's revision, not `{}`
        // (run 46265531351: `knownSent.first` held a revision).
        let macID = "mac-\(UUID().uuidString)"
        let channel = KnownDaemonChannel(workspaces: 1_000, advertisesKnown: true)
        defer { channel.finish() }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        var published = 0
        sync.onTree = { _ in published += 1 }
        await sync.bind(channel, macID: macID, owner: MockMacLink())
        let first = try await sync.listNow()
        #expect(first.workspaces.count == 1_000)
        let wholeLists = channel.wholeReplies
        // The bind's own check after its setup joined the first list (it may have listed twice,
        // by scheduling); counted from here, each list below is exactly one answer.
        let unchangedBefore = channel.unchangedReplies
        let publishedBefore = published
        // The phone asks with `{}` (or, from `bind`'s setup, with no `known`) before it holds a
        // revision, then only with the revision it got: it never sends one it was not given.
        // Which request comes first depends on when `bind`'s background check runs (ios-fast
        // run 46261124651 read the revision first), so check what each one carried, not its order.
        let current = channel.treeRevision
        #expect(channel.knownSent.allSatisfy { $0.isEmpty || $0["tree_revision"] as? String == current },
                "the phone sent a revision it was not given: \(channel.knownSent)")

        let before = channel.listBytes
        let clock = ContinuousClock()
        let started = clock.now
        for _ in 0..<5 { _ = try await sync.listNow() }
        let elapsed = clock.now - started
        let bytes = channel.listBytes - before
        #expect(channel.wholeReplies == wholeLists, "a list of the held tree read the whole tree again")
        #expect(channel.unchangedReplies - unchangedBefore == 5)
        #expect(channel.knownSent.last?["tree_revision"] as? String == channel.treeRevision)
        #expect(bytes < 5 * 400, "unchanged answers took \(bytes) bytes")
        #expect(published == publishedBefore, "an unchanged answer republished the tree")
        #expect(sync.tree?.workspaces.count == 1_000)
        print("KNOWN-PHONE workspaces=1000 whole_reply_bytes=\(channel.wholeReplyBytes) "
              + "unchanged_reply_bytes=\(bytes / 5) five_unchanged_lists=\(elapsed)")

        // A change moves the revision: the next list is the whole tree again.
        channel.bumpRevision()
        _ = try await sync.listNow()
        #expect(channel.wholeReplies == wholeLists + 1)
        await sync.unbind()
    }

    /// The setup list carries `known` on the last daemon's word: its reply holds the tree's
    /// revision, so the check after the list is drawn is answered `unchanged` (one whole tree
    /// per connection, not two).
    @Test func theSetupListHoldsTheRevision() async throws {
        let macID = "mac-\(UUID().uuidString)"
        let channel = KnownDaemonChannel(workspaces: 1_000, advertisesKnown: true)
        defer { channel.finish() }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let prepared = await WorkspaceSync.prepare(channel, deviceID: "test", deviceName: "iPhone", macID: macID, sendsKnown: true)
        await sync.bind(prepared, macID: macID, owner: MockMacLink())
        _ = try await sync.listNow()
        #expect(sync.tree?.workspaces.count == 1_000)
        #expect(channel.wholeReplies == 1, "the check after setup read the whole tree again")
        #expect(channel.unchangedReplies >= 1)
        #expect(channel.knownSent.first?.isEmpty == true)
        #expect(channel.knownSent.last?["tree_revision"] as? String == channel.treeRevision)
        await sync.unbind()
    }

    /// A Mac that refuses the setup list's `known` (the last Mac took it, this older one does
    /// not) still shows its list: listed again without it, and never sent it after.
    @Test func aRefusedSetupKnownListsAgainWithout() async throws {
        let macID = "mac-\(UUID().uuidString)"
        let channel = KnownDaemonChannel(workspaces: 3, advertisesKnown: false)
        defer { channel.finish() }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let prepared = await WorkspaceSync.prepare(channel, deviceID: "test", deviceName: "iPhone", macID: macID, sendsKnown: true)
        await sync.bind(prepared, macID: macID, owner: MockMacLink())
        #expect(sync.tree?.workspaces.count == 3)
        #expect(sync.lastError == nil)
        _ = try await sync.listNow()
        #expect(channel.refusedKnown == 1)
        await sync.unbind()
    }

    /// A redial to the same Mac (a foreground return, a network change) sends the revision of
    /// the tree the phone holds in its setup batch: an unchanged Mac answers `unchanged`, and the
    /// phone keeps its 1,000 rows without reading the whole tree again. A Mac whose tree moved
    /// meanwhile still sends it whole.
    @Test func aRedialToTheSameMacKeepsTheHeldTree() async throws {
        let macID = "mac-\(UUID().uuidString)"
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let first = KnownDaemonChannel(workspaces: 1_000, advertisesKnown: true)
        await sync.bind(await WorkspaceSync.prepare(first, deviceID: "test", deviceName: "iPhone",
                                                    macID: macID, sendsKnown: true), macID: macID, owner: MockMacLink())
        _ = try await sync.listNow()
        #expect(first.wholeReplies == 1)
        let wholeBytes = first.wholeReplyBytes

        let second = KnownDaemonChannel(workspaces: 1_000, advertisesKnown: true)
        let clock = ContinuousClock()
        let started = clock.now
        await sync.bind(await WorkspaceSync.prepare(second, deviceID: "test", deviceName: "iPhone",
                                                    macID: macID, sendsKnown: true), macID: macID, owner: MockMacLink())
        let elapsed = clock.now - started
        _ = try await sync.listNow()
        first.finish()
        #expect(second.wholeReplies == 0, "the redial read the whole tree again")
        #expect(second.unchangedReplies >= 1)
        #expect(second.knownSent.first?["tree_revision"] as? String == second.treeRevision)
        #expect(sync.tree?.workspaces.count == 1_000)
        #expect(sync.isStale == false)
        #expect(second.listBytes < 3 * 400, "the redial's lists took \(second.listBytes) bytes")
        print("REDIAL-HELD workspaces=1000 whole_tree_bytes=\(wholeBytes) redial_list_bytes=\(second.listBytes) "
              + "redial_bind=\(elapsed)")

        // The tree moved while the phone was away: the redial gets it whole.
        let third = KnownDaemonChannel(workspaces: 1_000, advertisesKnown: true)
        third.bumpRevision()
        await sync.bind(await WorkspaceSync.prepare(third, deviceID: "test", deviceName: "iPhone",
                                                    macID: macID, sendsKnown: true), macID: macID, owner: MockMacLink())
        _ = try await sync.listNow()
        second.finish()
        #expect(third.wholeReplies == 1)
        #expect(sync.tree?.workspaces.count == 1_000)
        await sync.unbind()
        third.finish()
    }

    /// A daemon that does not advertise the capability gets no `known` (its Mac
    /// lane refuses a field it does not know), and every list is the whole tree.
    @Test func anOlderDaemonNeverGetsKnown() async throws {
        let macID = "mac-\(UUID().uuidString)"
        let channel = KnownDaemonChannel(workspaces: 3, advertisesKnown: false)
        defer { channel.finish() }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(await WorkspaceSync.prepare(channel, deviceID: "test", deviceName: "iPhone", macID: macID, sendsKnown: false), macID: macID, owner: MockMacLink())
        let lists = channel.wholeReplies
        _ = try await sync.listNow()
        _ = try await sync.listNow()
        #expect(channel.knownSent.isEmpty)
        #expect(channel.refusedKnown == 0)
        #expect(channel.wholeReplies >= lists + 2)
        #expect(sync.tree?.workspaces.count == 3)
        await sync.unbind()
    }
}

/// A daemon behind its Mac lane: `list-workspaces` answers `unchanged` to a
/// current `known` when it advertises `list-workspaces-known-v1`, and refuses
/// `known` (as an older lane does) when it does not.
final class KnownDaemonChannel: LinkChannel, @unchecked Sendable {
    let id: UInt32 = 1
    private let advertisesKnown: Bool
    private let rows: String
    private let lock = NSLock()
    private var inbox: [Data] = []
    private var waiter: CheckedContinuation<Data?, Never>?
    private var closed = false
    private var revision = 1
    private var whole = 0
    private var unchanged = 0
    private var refused = 0
    private var bytes = 0
    private var lastWholeBytes = 0
    private var sentKnown: [[String: Any]] = []
    private var holdsList = false
    private var heldList: Data?
    private var onListHeld: (@Sendable () -> Void)?

    var treeRevision: String { lock.withLock { "boot.\(revision)" } }
    var wholeReplies: Int { lock.withLock { whole } }
    var unchangedReplies: Int { lock.withLock { unchanged } }
    var refusedKnown: Int { lock.withLock { refused } }
    var listBytes: Int { lock.withLock { bytes } }
    var wholeReplyBytes: Int { lock.withLock { lastWholeBytes } }
    var knownSent: [[String: Any]] { lock.withLock { sentKnown } }

    /// With `chat`, the first workspace also has a chat (surface 100, agent session `sess-1`).
    init(workspaces: Int, advertisesKnown: Bool, chat: Bool = false) {
        self.advertisesKnown = advertisesKnown
        rows = (0..<workspaces).map { index in
            let chatTab = chat && index == 0 ? "," + Self.chatTab : ""
            return #"{"id":\#(index + 1),"key":"ws\#(index)","name":"Workspace \#(index)","screens":[{"id":\#(index + 1),"active":true,"panes":[{"id":\#(index + 1),"tabs":[{"surface":\#(index + 1),"kind":"pty","title":"zsh \#(index)","cwd":"/Users/leo/projects/repo-\#(index)","git_branch":"feature/branch-\#(index)"}\#(chatTab)]}]}]}"#
        }.joined(separator: ",")
    }

    /// A chat tab (surface 100) bound to the agent session `sess-1`.
    static let chatTab = #"{"surface":100,"kind":"conversation","title":"","conversation":{"agent_session":{"host":"install:x","session":"sess-1","harness":"claude"}}}"#

    func bumpRevision() { lock.withLock { revision += 1 } }

    /// Holds the next `list-workspaces` reply until `releaseList()`: a list in flight. `held` runs
    /// once the request is in and its reply held.
    func holdNextList(held: @escaping @Sendable () -> Void) {
        lock.withLock {
            holdsList = true
            onListHeld = held
        }
    }

    /// Sends the held list reply, in order after what was sent before it.
    func releaseList() {
        lock.withLock {
            guard !closed, let reply = heldList else { return }
            heldList = nil
            deliver(reply)
        }
    }

    /// An event line (a title, a tree delta), in order with the replies.
    func emit(_ line: String) {
        lock.withLock {
            guard !closed else { return }
            deliver(Data((line + "\n").utf8))
        }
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
                let capabilities = advertisesKnown ? #"["list-workspaces-known-v1"]"# : "[]"
                push(id: id, body: #"{"ok":true,"data":{"app":"cmux-tui","version":"test","protocol":12,"capabilities":\#(capabilities)}}"#)
            case "list-agents":
                push(id: id, body: #"{"ok":true,"data":{"agents":[]}}"#)
            case "list-workspaces":
                push(id: id, body: list(known: request["known"]), counted: true)
            default:
                push(id: id, body: #"{"ok":true,"data":{}}"#)
            }
        }
    }

    private func list(known: Any?) -> String {
        lock.withLock {
            let identity = #""registry_id":"r","generation":"g","workspace_revision":\#(revision),"pane_revision":1,"terminal_revision":1"#
            guard let known else {
                whole += 1
                return #"{"ok":true,"data":{\#(identity),"workspaces":[\#(rows)]}}"#
            }
            guard advertisesKnown else {
                refused += 1
                return #"{"ok":false,"error":"list-workspaces does not take known from a phone","error_code":"forbidden"}"#
            }
            let held = known as? [String: Any] ?? [:]
            sentKnown.append(held)
            let current = "boot.\(revision)"
            if held["tree_revision"] as? String == current, held["registry_id"] as? String == "r",
               held["generation"] as? String == "g", held["workspace_revision"] as? Int == revision,
               held["pane_revision"] as? Int == 1, held["terminal_revision"] as? Int == 1 {
                unchanged += 1
                return #"{"ok":true,"data":{"unchanged":true,"workspaces":[],\#(identity),"tree_revision":"\#(current)"}}"#
            }
            whole += 1
            return #"{"ok":true,"data":{\#(identity),"tree_revision":"\#(current)","workspaces":[\#(rows)]}}"#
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

    private func push(id: String, body: String, counted: Bool = false) {
        let data = Data(("{\"id\":\"\(id)\"," + String(body.dropFirst()) + "\n").utf8)
        let held: (@Sendable () -> Void)? = lock.withLock {
            guard !closed else { return nil }
            if counted {
                bytes += data.count
                if !body.contains(#""unchanged":true"#) { lastWholeBytes = data.count }
                if holdsList {
                    holdsList = false
                    heldList = data
                    defer { onListHeld = nil }
                    return onListHeld
                }
            }
            deliver(data)
            return nil
        }
        held?()
    }

    /// Hands `data` to the waiting read, else queues it. The lock is held.
    private func deliver(_ data: Data) {
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: data)
        } else {
            inbox.append(data)
        }
    }
}
