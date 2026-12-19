import CmuxNextWakeups
import CmuxRemoteLayerWire
import Darwin
import Dispatch
import Foundation

/// A single reader consumes the helper's replies in wire order. Keep only messages the probe can use.
/// Overflow, a fatal error, EOF and cancellation all stop the reader, even during a deadline.
nonisolated final class RemoteLayerDoctorProbe: Sendable {
    private struct Reply: Sendable {
        let message: RemoteLayerMessage?
        var time = DispatchTime.now().uptimeNanoseconds
    }

    let pid: pid_t
    private let channel: RemoteLayerChannel
    private let replies = AsyncStream.makeStream(of: Reply.self, bufferingPolicy: .bufferingOldest(8))
    private let exits = AsyncStream.makeStream(of: RemoteLayerHelperExit.self, bufferingPolicy: .bufferingOldest(1))
    private let ending: RemoteLayerHelperEnding

    init(handle: RemoteLayerHelperHandle, launcher: any RemoteLayerHelperLaunching) {
        pid = handle.pid
        ending = RemoteLayerHelperEnding(pid: pid)
        let inbox = replies.continuation
        channel = RemoteLayerChannel(fd: handle.fd, queue: DispatchQueue(label: "cmux.remote-layer.doctor"),
                                     onMessage: { message in
            switch message {
            case .ready, .context, .ack, .picture, .resized, .fenceReleased:
                if case .dropped = inbox.yield(Reply(message: message)) { inbox.finish() }
            case .error(let problem) where problem.fatal: inbox.finish()
            default: break
            }
        }, onClose: { _ in inbox.finish() })
        let exit = exits.continuation
        launcher.watchExit(of: pid) { [ending] result in
            ending.markEnded()
            inbox.finish()
            exit.yield(result)
            exit.finish()
        }
    }

    func close(terminate: @Sendable (RemoteLayerHelperEnding) -> Void) {
        channel.close()
        replies.continuation.finish()
        exits.continuation.finish()
        terminate(ending)
    }

    var hasExited: Bool { ending.hasEnded }

    func quit(timeout: Duration) async -> RemoteLayerHelperExit? {
        guard !hasExited, channel.send(.quit) else { return nil }
        let timer = DemandTimer(owner: "cmux.remote-layer.doctor.quit")
        defer { timer.cancel() }
        let exit = exits.continuation
        timer.schedule(after: timeout) { exit.finish() }
        for await result in exits.stream { return result }
        return nil
    }

    private func receive(since start: UInt64, until deadline: UInt64,
                         matching: (RemoteLayerMessage) -> Bool) async -> RemoteLayerMessage? {
        let now = DispatchTime.now().uptimeNanoseconds
        guard now < deadline else { return nil }
        let timer = DemandTimer(owner: "cmux.remote-layer.doctor.response")
        defer { timer.cancel() }
        let inbox = replies.continuation
        timer.schedule(after: .nanoseconds(Int64(deadline - now))) { inbox.yield(Reply(message: nil, time: deadline)) }
        for await reply in replies.stream {
            guard reply.time <= deadline, !Task.isCancelled else { break }
            // A timer already firing as a request finished can wake the next reader.
            guard let message = reply.message else {
                if reply.time >= deadline { break }
                continue
            }
            if reply.time >= start, matching(message) { return message }
        }
        return nil
    }

    func handshake(nanos: UInt64) async -> RemoteLayerMessage.Ready? {
        let deadline = DispatchTime.now().uptimeNanoseconds + nanos
        let hello = RemoteLayerMessage.Hello(
            geometry: .init(width: 480, height: 320, screenX: 0, screenY: 0, scale: 1),
            appearance: .init(dark: false, background: "#ffffff", foreground: "#000000", accent: "#007aff"),
            focused: true, active: true, canvas: false)
        // The SDK sends ready as soon as it connects. A context must follow it, never precede it.
        let handshakeMessage: (RemoteLayerMessage) -> Bool = {
            switch $0 {
            case .ready, .context: true
            default: false
            }
        }
        guard channel.send(.hello(hello)),
              case .ready(let ready)? = await receive(since: 0, until: deadline, matching: handshakeMessage),
              ready.version == remoteLayerProtocolVersion, ready.pid == pid,
              case .context(let context)? = await receive(since: 0, until: deadline, matching: handshakeMessage),
              context.id != 0 else { return nil }
        return ready
    }

    func ping(_ seq: UInt64, after state: RemoteLayerMessage? = nil, nanos: UInt64) async -> Bool {
        if let state, !channel.send(state) { return false }
        let start = DispatchTime.now().uptimeNanoseconds
        guard channel.send(.ping(.init(seq: seq))) else { return false }
        return await receive(since: start, until: start + nanos) {
            if case .ack(let ack) = $0 { return ack.seq == seq }
            return false
        } != nil
    }

    func draw(width: Double, height: Double, id: UInt64, nanos: UInt64) async -> Bool {
        let start = DispatchTime.now().uptimeNanoseconds
        guard channel.send(.geometry(.init(width: width, height: height, screenX: 0, screenY: 0, scale: 1))) else { return false }
        let resized = await receive(since: start, until: start + nanos) {
            guard case .resized(let size) = $0 else { return false }
            return size.width == width && size.height == height && size.fence == nil
        }
        let requested = DispatchTime.now().uptimeNanoseconds
        guard resized != nil, channel.send(.snapshot(.init(id: id))) else { return false }
        let reply = await receive(since: requested, until: requested + nanos) {
            if case .picture(let image) = $0 { return image.id == id }
            return false
        }
        // The SDK uses the display's scale, falling back to 1 or 0.5 for a large picture.
        guard case .picture(let image)? = reply, (0.5...2).contains(image.scale),
              let png = RemoteLayerPNG(base64: image.png, maxBytes: 3 * 1024 * 1024,
                                       maxWidth: Int(width * image.scale), maxHeight: Int(height * image.scale)),
              png.width == Int(width * image.scale), png.height == Int(height * image.scale) else { return false }
        return png.decode() != nil
    }

    /// A stand-in receive right takes the place of the window's fence. Keep it live through the reply.
    /// The helper receives the send right and the same numbered deadline over the real Mach transport.
    func fence(_ number: UInt64, service: String, nanos: UInt64) async -> Bool {
        guard let outbox = RemoteLayerFenceOutbox(service: service, peer: pid) else { return false }
        var port: mach_port_t = 0
        guard mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &port) == KERN_SUCCESS else { return false }
        defer { mach_port_mod_refs(mach_task_self_, port, MACH_PORT_RIGHT_RECEIVE, -1) }
        guard mach_port_insert_right(mach_task_self_, port, port, mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND)) == KERN_SUCCESS else {
            return false
        }
        let width = 320 + Double(number * 16)
        let height = 200 + Double(number * 8)
        let start = DispatchTime.now().uptimeNanoseconds
        let deadline = start + nanos
        guard outbox.send(port, number: number, deadline: deadline),
              channel.send(.geometry(.init(width: width, height: height, screenX: 0, screenY: 0, scale: 1, fence: number))) else {
            return false
        }
        return await receive(since: start, until: deadline) {
            switch $0 {
            case .resized(let size): size.fence == number && size.width == width && size.height == height
            case .fenceReleased(let released): released.fence == number
            default: false
            }
        } != nil
    }
}
