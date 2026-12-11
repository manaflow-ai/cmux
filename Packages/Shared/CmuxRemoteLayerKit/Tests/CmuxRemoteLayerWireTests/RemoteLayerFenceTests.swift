import Darwin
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
            #expect(outbox.send(port, number: UInt64(index + 1)))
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
        #expect(outbox.send(port, number: 1))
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
        #expect(outbox.send(port, number: 1))
        let taken = inbox.take(through: 1)
        #expect(taken.map(\.number) == [1])
        taken.forEach { RemoteLayerFenceInbox.release($0.port) }
        #expect(Self.sendRights(port) == 0)
    }

    @Test("a full inbox refuses at once, and the refused fence is released, not leaked")
    func fullInbox() throws {
        let inbox = try #require(RemoteLayerFenceInbox(sender: getpid()))
        let outbox = try #require(RemoteLayerFenceOutbox(service: inbox.name))
        var sent: [mach_port_t] = []
        var refused: mach_port_t?
        for number in 1...4_096 {
            let port = Self.fencePort()
            guard outbox.send(port, number: UInt64(number)) else {
                refused = port
                break
            }
            sent.append(port)
        }
        let port = try #require(refused)
        #expect(Self.sendRights(port) == 0)
        let taken = inbox.take(through: UInt64(sent.count))
        #expect(taken.count == sent.count)
        taken.forEach { RemoteLayerFenceInbox.release($0.port) }
        for fence in sent + [port] { mach_port_mod_refs(mach_task_self_, fence, MACH_PORT_RIGHT_RECEIVE, -1) }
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
        #expect(outbox.send(port, number: 1) == false)
        #expect(Self.sendRights(port) == 0)
    }
}
