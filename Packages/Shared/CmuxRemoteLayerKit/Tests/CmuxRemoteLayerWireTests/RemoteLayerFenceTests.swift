import Darwin
import Dispatch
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
        let outbox = try #require(RemoteLayerFenceOutbox(service: inbox.name))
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

    @Test("fences from another process are dropped")
    func otherSender() throws {
        let inbox = try #require(RemoteLayerFenceInbox(sender: getppid()))
        let outbox = try #require(RemoteLayerFenceOutbox(service: inbox.name))
        let port = Self.fencePort()
        #expect(outbox.send(port, number: 1, deadline: 0))
        #expect(inbox.take(through: 1).isEmpty)
        #expect(Self.sendRights(port) == 0)  // dropped and released, never held
    }

    @Test("a message that is not a fence does not hold back the fences queued behind it")
    func junkFirst() throws {
        let inbox = try #require(RemoteLayerFenceInbox(sender: getpid()))
        let outbox = try #require(RemoteLayerFenceOutbox(service: inbox.name))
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
        let outbox = try #require(RemoteLayerFenceOutbox(service: inbox.name))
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
        let outbox = try #require(RemoteLayerFenceOutbox(service: inbox.name))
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
        let outbox = try #require(RemoteLayerFenceOutbox(service: inbox.name))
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
        let outbox = try #require(RemoteLayerFenceOutbox(service: inbox.name))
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
        let outbox = try #require(RemoteLayerFenceOutbox(service: inbox.name))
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
        let checkIn = try #require(RemoteLayerBootstrap.checkIn)
        let name = "com.cmuxterm.remote-layer.fence.\(getpid()).full.\(UInt64.random(in: 1...UInt64.max))"
        var receive: mach_port_t = 0
        let result = RemoteLayerBootstrap.withPort { bootstrap in name.withCString { checkIn(bootstrap, $0, &receive) } }
        #expect(result == KERN_SUCCESS)
        defer { mach_port_mod_refs(mach_task_self_, receive, MACH_PORT_RIGHT_RECEIVE, -1) }
        var limits = mach_port_limits_t(mpl_qlimit: 1)
        _ = withUnsafeMutablePointer(to: &limits) {
            $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                mach_port_set_attributes(mach_task_self_, receive, MACH_PORT_LIMITS_INFO, $0, 1)
            }
        }
        let outbox = try #require(RemoteLayerFenceOutbox(service: name))
        let first = Self.fencePort()
        #expect(outbox.send(first, number: 1, deadline: 0))
        let refused = Self.fencePort()
        #expect(outbox.send(refused, number: 2, deadline: 0) == false)
        #expect(Self.sendRights(refused) == 0)
        for fence in [first, refused] { mach_port_mod_refs(mach_task_self_, fence, MACH_PORT_RIGHT_RECEIVE, -1) }
    }

    @Test("an outbox is only for a fence service name, and a gone inbox refuses at once and releases the fence")
    func refusals() throws {
        #expect(RemoteLayerFenceOutbox(service: "com.apple.windowserver.active") == nil)
        #expect(RemoteLayerFenceOutbox(service: "com.cmuxterm.remote-layer.fence.nobody") == nil)
        var inbox = RemoteLayerFenceInbox(sender: getpid())
        let name = try #require(inbox?.name)
        let outbox = try #require(RemoteLayerFenceOutbox(service: name))
        inbox = nil
        let port = Self.fencePort()
        #expect(outbox.send(port, number: 1, deadline: 0) == false)
        #expect(Self.sendRights(port) == 0)
    }
}
