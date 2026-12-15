import Darwin
import Dispatch
import Foundation
import os
import Testing
@testable import CmuxRemoteLayerWire

/// The path fence ports take from cmux to a helper (``RemoteLayerFenceOutbox`` to ``RemoteLayerFenceInbox``), in one
/// process: cmux and the helper are the same pid here, which is what the inbox checks the sender against.
@Suite("Resize fences", .serialized)
struct RemoteLayerFenceTests {
    /// A port with a receive right and one send right, as `-[CAContext createFencePort]` hands out.
    static func fencePort() -> mach_port_t {
        var port: mach_port_t = 0
        mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &port)
        mach_port_insert_right(mach_task_self_, port, port, mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND))
        return port
    }

    static func sendRights(_ port: mach_port_t) -> mach_port_urefs_t {
        var refs: mach_port_urefs_t = 0
        mach_port_get_refs(mach_task_self_, port, MACH_PORT_RIGHT_SEND, &refs)
        return refs
    }

    @Test("a take hands over a fence and the older ones still waiting, newest first, once")
    func sendAndTake() throws {
        let inbox = try #require(RemoteLayerFenceInbox(sender: getpid()))
        #expect(inbox.name.hasPrefix("com.cmuxterm.remote-layer.fence.\(getpid())."))
        let outbox = try #require(RemoteLayerFenceOutbox(service: inbox.name, peer: getpid()))
        let ports = (0..<3).map { _ in Self.fencePort() }
        for (index, port) in ports.enumerated() {
            #expect(outbox.send(port, number: UInt64(index + 1), deadline: 0))
        }
        // The helper draws size 2 without drawing 1: it carries 2, and releases 1 with that commit.
        // (A send right that comes back to this task keeps its name here.)
        let second = inbox.take(through: 2)
        #expect(second.map(\.number) == [2, 1])
        #expect(second.map(\.port) == [ports[1], ports[0]])
        #expect(inbox.take(through: 2).isEmpty)
        let third = inbox.take(through: 3)
        #expect(third.map(\.number) == [3])
        #expect(third.map(\.port) == [ports[2]])
        #expect(inbox.take(through: 4).isEmpty)
        (second + third).forEach { RemoteLayerFenceInbox.release($0.port) }
        // Every send right went to the inbox and was released there: no fence is held.
        for port in ports { #expect(Self.sendRights(port) == 0) }
    }

    @Test("the deadline each fence came with is kept for measuring, after it is taken or let go")
    func deadlines() throws {
        let inbox = try #require(RemoteLayerFenceInbox(sender: getpid()))
        let outbox = try #require(RemoteLayerFenceOutbox(service: inbox.name, peer: getpid()))
        let far = DispatchTime.now().uptimeNanoseconds + 10_000_000_000
        #expect(outbox.send(Self.fencePort(), number: 1, deadline: far))
        #expect(outbox.send(Self.fencePort(), number: 2, deadline: far + 1))
        let taken = inbox.take(through: 2)
        taken.forEach { RemoteLayerFenceInbox.release($0.port) }
        #expect(inbox.deadline(of: 1) == far)
        #expect(inbox.deadline(of: 2) == far + 1)
        #expect(inbox.deadline(of: 3) == nil)
        // Only the newest are kept.
        for number in UInt64(3)...200 { #expect(outbox.send(Self.fencePort(), number: number, deadline: far)) }
        inbox.take(through: 200).forEach { RemoteLayerFenceInbox.release($0.port) }
        #expect(inbox.deadline(of: 1) == nil)
        #expect(inbox.deadline(of: 200) == far)
    }

    @Test("fences from another process are dropped")
    func otherSender() throws {
        let inbox = try #require(RemoteLayerFenceInbox(sender: getppid()))
        let outbox = try #require(RemoteLayerFenceOutbox(service: inbox.name, peer: getpid()))
        let port = Self.fencePort()
        #expect(outbox.send(port, number: 1, deadline: 0))
        #expect(inbox.take(through: 1).isEmpty)
        #expect(Self.sendRights(port) == 0)  // dropped and released, never held
    }

    @Test("a message that is not a fence does not hold back the fences queued behind it")
    func junkFirst() throws {
        let inbox = try #require(RemoteLayerFenceInbox(sender: getpid()))
        let outbox = try #require(RemoteLayerFenceOutbox(service: inbox.name, peer: getpid()))
        // Any process can send to the name: a message too large for a fence comes first.
        let lookUp = try #require(RemoteLayerBootstrap.lookUp)
        var right: mach_port_t = 0
        let looked = RemoteLayerBootstrap.withPort { bootstrap in inbox.name.withCString { lookUp(bootstrap, $0, &right) } }
        #expect(looked == KERN_SUCCESS)
        let size = 512
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
        defer { buffer.deallocate() }
        buffer.initializeMemory(as: UInt8.self, repeating: 0, count: size)
        let header = buffer.bindMemory(to: mach_msg_header_t.self, capacity: 1)
        header.pointee.msgh_bits = mach_msg_bits_t(MACH_MSG_TYPE_COPY_SEND)
        header.pointee.msgh_size = mach_msg_size_t(size)
        header.pointee.msgh_remote_port = right
        header.pointee.msgh_id = 7
        #expect(mach_msg(header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, mach_msg_size_t(size), 0, mach_port_name_t(MACH_PORT_NULL), 0,
                         mach_port_name_t(MACH_PORT_NULL)) == MACH_MSG_SUCCESS)
        mach_port_deallocate(mach_task_self_, right)
        let port = Self.fencePort()
        #expect(outbox.send(port, number: 1, deadline: 0))
        let taken = inbox.take(through: 1)
        #expect(taken.map(\.number) == [1])
        taken.forEach { RemoteLayerFenceInbox.release($0.port) }
        #expect(Self.sendRights(port) == 0)
    }

    /// Fences the inbox let go on its own thread, with when (uptime nanoseconds).
    final class Releases: Sendable {
        let seen = OSAllocatedUnfairLock(initialState: [(fence: UInt64, at: UInt64)]())
        var fences: [UInt64] { seen.withLock { $0.map(\.fence) } }

        func record(_ fence: UInt64) {
            seen.withLock { $0.append((fence, DispatchTime.now().uptimeNanoseconds)) }
        }

        /// The first release of `fence` or newer, waiting up to two seconds.
        func wait(for fence: UInt64) async throws -> UInt64? {
            for _ in 0..<200 {
                if let at = seen.withLock({ $0.first { $0.fence >= fence }?.at }) { return at }
                try await Task.sleep(for: .milliseconds(10))
            }
            return nil
        }
    }

    static func deadline(in milliseconds: UInt64) -> UInt64 {
        DispatchTime.now().uptimeNanoseconds + milliseconds * 1_000_000
    }

    @Test("a fence the main thread does not take by its deadline is let go on the inbox's own thread")
    func deadlinePasses() async throws {
        let releases = Releases()
        let inbox = try #require(RemoteLayerFenceInbox(sender: getpid()) { releases.record($0) })
        let outbox = try #require(RemoteLayerFenceOutbox(service: inbox.name, peer: getpid()))
        let port = Self.fencePort()
        let deadline = Self.deadline(in: 30)
        #expect(outbox.send(port, number: 1, deadline: deadline))
        // Nothing on this thread takes it: the main thread is hung, say.
        let at = try #require(try await releases.wait(for: 1))
        #expect(at >= deadline)
        #expect(Self.sendRights(port) == 0)
        #expect(inbox.released == 1)
        #expect(inbox.take(through: 1).isEmpty)
    }

    @Test("a fence the main thread cannot draw by its deadline is let go at once, without holding cmux")
    func outOfReach() async throws {
        let releases = Releases()
        let inbox = try #require(RemoteLayerFenceInbox(sender: getpid()) { releases.record($0) })
        let outbox = try #require(RemoteLayerFenceOutbox(service: inbox.name, peer: getpid()))
        // Draws take 100 ms (three in a row: the estimate rises halfway each time, to 87.5 ms), and another one just
        // started.
        for _ in 0..<3 {
            inbox.drawStarted()
            try await Task.sleep(for: .milliseconds(100))
            inbox.drawEnded()
        }
        inbox.drawStarted()
        // The size this fence names can be drawn only after the draw under way: about 175 ms from now, past its
        // 150 ms deadline.
        let port = Self.fencePort()
        let sent = DispatchTime.now().uptimeNanoseconds
        let deadline = Self.deadline(in: 150)
        #expect(outbox.send(port, number: 1, deadline: deadline))
        let at = try #require(try await releases.wait(for: 1))
        #expect(at - sent < 100_000_000)  // at once, well before the deadline
        #expect(Self.sendRights(port) == 0)
        inbox.drawEnded()
    }

    @Test("one slow draw does not let the next fences go: the estimate rises halfway")
    func oneSlowDraw() async throws {
        let releases = Releases()
        let inbox = try #require(RemoteLayerFenceInbox(sender: getpid()) { releases.record($0) })
        let outbox = try #require(RemoteLayerFenceOutbox(service: inbox.name, peer: getpid()))
        inbox.drawStarted()
        try await Task.sleep(for: .milliseconds(100))
        inbox.drawEnded()
        // Estimate 50 ms; the main thread is idle: a fence 80 ms out is kept for it.
        #expect(outbox.send(Self.fencePort(), number: 1, deadline: Self.deadline(in: 80)))
        try await Task.sleep(for: .milliseconds(20))
        let taken = inbox.take(through: 1)
        #expect(taken.map(\.number) == [1])
        taken.forEach { RemoteLayerFenceInbox.release($0.port) }
        #expect(releases.fences.isEmpty)
    }

    @Test("a fence with less than a commit's time left is let go when the main thread takes it, not handed over")
    func tooLateToCommit() throws {
        let releases = Releases()
        let inbox = try #require(RemoteLayerFenceInbox(sender: getpid()) { releases.record($0) })
        let outbox = try #require(RemoteLayerFenceOutbox(service: inbox.name, peer: getpid()))
        let late = Self.fencePort()
        #expect(outbox.send(late, number: 1, deadline: Self.deadline(in: 0) + 500_000))  // 0.5 ms left
        let early = Self.fencePort()
        #expect(outbox.send(early, number: 2, deadline: Self.deadline(in: 500)))
        let taken = inbox.take(through: 2)
        #expect(taken.map(\.number) == [2])
        taken.forEach { RemoteLayerFenceInbox.release($0.port) }
        #expect(releases.fences == [1])
        #expect(Self.sendRights(late) == 0)
        #expect(Self.sendRights(early) == 0)
    }

    @Test("after a fence lapses, new ones go at once until the main thread takes again")
    func behind() async throws {
        let releases = Releases()
        let inbox = try #require(RemoteLayerFenceInbox(sender: getpid()) { releases.record($0) })
        let outbox = try #require(RemoteLayerFenceOutbox(service: inbox.name, peer: getpid()))
        #expect(outbox.send(Self.fencePort(), number: 1, deadline: Self.deadline(in: 20)))
        #expect(try await releases.wait(for: 1) != nil)
        // The main thread is still behind: fence 2 does not wait for it.
        let second = Self.fencePort()
        let sent = DispatchTime.now().uptimeNanoseconds
        #expect(outbox.send(second, number: 2, deadline: Self.deadline(in: 1_000)))
        let at = try #require(try await releases.wait(for: 2))
        #expect(at - sent < 500_000_000)
        #expect(Self.sendRights(second) == 0)
        // It caught up (took, even nothing): fences wait for it again.
        #expect(inbox.take(through: 2).isEmpty)
        let third = Self.fencePort()
        #expect(outbox.send(third, number: 3, deadline: Self.deadline(in: 1_000)))
        let taken = inbox.take(through: 3)
        #expect(taken.map(\.number) == [3])
        taken.forEach { RemoteLayerFenceInbox.release($0.port) }
        #expect(releases.fences == [1, 2])
    }

    @Test("a full queue refuses at once, and the refused fence is released, not leaked")
    func fullQueue() throws {
        // A receive port nobody reads, with room for one message, under a fence service name.
        let name = "com.cmuxterm.remote-layer.fence.\(getpid()).full\(UInt64.random(in: 1...UInt64.max))"
        let receive = try #require(Self.checkIn(name))
        defer { mach_port_mod_refs(mach_task_self_, receive, MACH_PORT_RIGHT_RECEIVE, -1) }
        var limits = mach_port_limits_t(mpl_qlimit: 1)
        _ = withUnsafeMutablePointer(to: &limits) {
            $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                mach_port_set_attributes(mach_task_self_, receive, MACH_PORT_LIMITS_INFO, $0, 1)
            }
        }
        let outbox = try #require(RemoteLayerFenceOutbox(service: name, peer: getpid()))
        let first = Self.fencePort()
        #expect(outbox.send(first, number: 1, deadline: 0))
        let refused = Self.fencePort()
        #expect(outbox.send(refused, number: 2, deadline: 0) == false)
        #expect(Self.sendRights(refused) == 0)
        for fence in [first, refused] { mach_port_mod_refs(mach_task_self_, fence, MACH_PORT_RIGHT_RECEIVE, -1) }
    }

    /// A receive right checked in under `name`, as any process can; nil when the bootstrap server refuses.
    static func checkIn(_ name: String) -> mach_port_t? {
        guard let checkIn = RemoteLayerBootstrap.checkIn else { return nil }
        var receive: mach_port_t = 0
        let result = RemoteLayerBootstrap.withPort { bootstrap in name.withCString { checkIn(bootstrap, $0, &receive) } }
        return result == KERN_SUCCESS && receive != 0 ? receive : nil
    }

    @Test("an outbox is only for a fence service name, and a gone inbox refuses at once and releases the fence")
    func refusals() throws {
        #expect(RemoteLayerFenceOutbox(service: "com.apple.windowserver.active", peer: getpid()) == nil)
        #expect(RemoteLayerFenceOutbox(service: "com.cmuxterm.remote-layer.fence.nobody", peer: getpid()) == nil)
        var inbox = RemoteLayerFenceInbox(sender: getpid())
        let name = try #require(inbox?.name)
        let outbox = try #require(RemoteLayerFenceOutbox(service: name, peer: getpid()))
        inbox = nil
        let port = Self.fencePort()
        #expect(outbox.send(port, number: 1, deadline: 0) == false)
        #expect(Self.sendRights(port) == 0)
    }

    @Test("an inbox name is taken only with the pid of the process on the other end of the socket")
    func boundToThePeer() throws {
        // The SDK's own inbox: named for its process, which is the peer here.
        let inbox = try #require(RemoteLayerFenceInbox(sender: getpid()))
        #expect(RemoteLayerFenceOutbox.isService(inbox.name, of: getpid()))
        #expect(RemoteLayerFenceOutbox(service: inbox.name, peer: getpid()) != nil)
        // The same real inbox, named by a helper whose socket peer is another process: refused.
        #expect(RemoteLayerFenceOutbox(service: inbox.name, peer: getppid()) == nil)
        // A name another process (the parent's pid stands for it) checked in: a helper that names it gets no outbox,
        // though the name is there; only that process's own socket would.
        let other = "com.cmuxterm.remote-layer.fence.\(getppid()).\(UInt64.random(in: 1...UInt64.max))"
        let otherRight = try #require(Self.checkIn(other))
        defer { mach_port_mod_refs(mach_task_self_, otherRight, MACH_PORT_RIGHT_RECEIVE, -1) }
        #expect(RemoteLayerFenceOutbox(service: other, peer: getpid()) == nil)
        #expect(RemoteLayerFenceOutbox(service: other, peer: getppid()) != nil)
        // Names checked in under the prefix that are not `<prefix><peer pid>.<token>`: refused, though each is there.
        let token = UInt64.random(in: 1...UInt64.max)
        let malformed = [
            "com.cmuxterm.remote-layer.fence.\(getpid())x\(token)",
            "com.cmuxterm.remote-layer.fence.\(getpid()).",
            "com.cmuxterm.remote-layer.fence.0\(getpid()).\(token)",
            "com.cmuxterm.remote-layer.fence.\(getpid()).\(token).extra",
            "com.cmuxterm.remote-layer.fence.\(getpid()).\(token) ",
            "com.cmuxterm.remote-layer.fence.\(getpid()).\(String(repeating: "7", count: 65))",
            "com.cmuxterm.remote-layer.fence..\(getpid()).\(token)",
        ]
        for name in malformed {
            let right = try #require(Self.checkIn(name), "\(name)")
            defer { mach_port_mod_refs(mach_task_self_, right, MACH_PORT_RIGHT_RECEIVE, -1) }
            #expect(RemoteLayerFenceOutbox(service: name, peer: getpid()) == nil, "\(name)")
        }
        // A token of letters, digits, `_` and `-` (a UUID, say) is a helper's own choice.
        let uuid = "com.cmuxterm.remote-layer.fence.\(getpid()).\(UUID().uuidString)_x"
        let uuidRight = try #require(Self.checkIn(uuid))
        defer { mach_port_mod_refs(mach_task_self_, uuidRight, MACH_PORT_RIGHT_RECEIVE, -1) }
        #expect(RemoteLayerFenceOutbox(service: uuid, peer: getpid()) != nil)
        // No peer pid (the kernel could not say): nothing is named for it.
        #expect(RemoteLayerFenceOutbox.isService("com.cmuxterm.remote-layer.fence.0.1", of: 0) == false)
    }
}
