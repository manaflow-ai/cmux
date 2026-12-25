import CmuxNextCompat
import CmuxNextWakeups
import CmuxRemoteLayerWire
import Darwin
import Dispatch
import Foundation

/// Why a helper did not finish the handshake, in terms a helper's author can act on.
nonisolated enum RemoteLayerHandshakeFailure: Error, Equatable, Sendable {
    /// The process ended before it finished the handshake: it crashed, was killed, or exited on launch.
    case ended(RemoteLayerHelperExit)
    /// The process is running but the pane channel closed: it never reached, or closed, CMUX_REMOTE_LAYER_FD.
    case channelClosed(RemoteLayerChannel.CloseReason)
    /// Running, channel open, and not a single message back.
    case silent
    /// It sent something, but never ready.
    case noReady
    case contextBeforeReady
    case version(Int)
    case pid(Int32)
    case noContext
    case zeroContext

    var detail: String {
        switch self {
        case .ended(let exit): "the helper ended before the handshake (\(exit))"
        case .channelClosed(let reason): "the pane channel closed while the helper kept running (\(reason))"
        case .silent: "no reply to hello: the helper is running but never answered"
        case .noReady: "the helper sent messages but never ready"
        case .contextBeforeReady: "context arrived before ready"
        case .version(let version): "ready reports protocol version \(version); this cmux speaks version \(remoteLayerProtocolVersion)"
        case .pid(let pid): "ready reports pid \(pid), not the helper's own"
        case .noContext: "ready arrived but no context followed"
        case .zeroContext: "context ID is 0"
        }
    }

    var fix: String {
        switch self {
        case .ended(.signaled(SIGKILL)), .ended(.signaled(SIGBUS)):
            "macOS killed it on launch. Check Console for a code signing crash: sign every nested framework "
                + "with the same Team ID as the app (codesign --verify --deep --strict)."
        case .ended:
            "It crashed or exited on launch. Run the executable directly to see its output, and fix the crash before cmux sends hello."
        case .channelClosed:
            "Connect with the descriptor in CMUX_REMOTE_LAYER_FD (the SDK's RemoteLayerHelper does this), "
                + "keep it open and write only protocol frames to it."
        case .silent:
            "Start RemoteLayerHelper on launch and keep the main run loop free; cmux waits 10 s for ready."
        case .noReady, .contextBeforeReady:
            "Send ready first, then context, as the SDK does."
        case .version:
            "Build the helper against a CmuxRemoteLayerKit that speaks protocol version \(remoteLayerProtocolVersion), or update cmux."
        case .pid:
            "Report getpid() in ready; do not answer from a child or another process."
        case .noContext, .zeroContext:
            "Publish the window's layer with a nonzero CAContext ID right after ready."
        }
    }
}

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
    /// What the reader and the exit watcher learned, shared with their callbacks.
    private final class Seen: Sendable {
        let exit = Mutex<RemoteLayerHelperExit?>(nil)
        let waiters = Mutex<[AsyncStream<Void>.Continuation]>([])
        let close = Mutex<RemoteLayerChannel.CloseReason?>(nil)
        let anything = Mutex(false)
        /// The surface the doctor opened on a version 2 helper; its replies arrive in `surface.message` envelopes.
        let surface = Mutex<RemoteLayerSurfaceID?>(nil)

        func wakeWaiters() {
            for waiter in waiters.withLock({ list in defer { list = [] }; return list }) { waiter.finish() }
        }
    }

    private let seen: Seen
    private let ending: RemoteLayerHelperEnding

    init(handle: RemoteLayerHelperHandle, launcher: any RemoteLayerHelperLaunching) {
        pid = handle.pid
        ending = RemoteLayerHelperEnding(pid: pid)
        let inbox = replies.continuation
        let seen = Seen()
        self.seen = seen
        channel = RemoteLayerChannel(fd: handle.fd, queue: DispatchQueue(label: "cmux.remote-layer.doctor"),
                                     onMessage: { received in
            seen.anything.withLock { $0 = true }
            var message = received
            if case .surface(let id, let inner) = received {
                guard seen.surface.withLock({ $0 }) == id else { return }
                message = inner
            }
            switch message {
            case .ready, .context, .ack, .picture, .resized, .fenceReleased:
                if case .dropped = inbox.yield(Reply(message: message)) { inbox.finish() }
            case .error(let problem) where problem.fatal: inbox.finish()
            default: break
            }
        }, onClose: { reason in
            seen.close.withLock { if $0 == nil { $0 = reason } }
            inbox.finish()
        })
        launcher.watchExit(of: pid) { [ending] result in
            seen.exit.withLock { $0 = result }
            ending.markEnded()
            inbox.finish()
            seen.wakeWaiters()
        }
    }

    func close(terminate: @Sendable (RemoteLayerHelperEnding) -> Void) {
        channel.close()
        replies.continuation.finish()
        seen.wakeWaiters()
        terminate(ending)
    }

    var hasExited: Bool { ending.hasEnded }

    func quit(timeout: Duration) async -> RemoteLayerHelperExit? {
        guard !hasExited, channel.send(.quit) else { return nil }
        return await waitForExit(timeout: timeout)
    }

    /// The exit, once the helper ends or `timeout` passes (nil: still running).
    func waitForExit(timeout: Duration) async -> RemoteLayerHelperExit? {
        if let exit = seen.exit.withLock({ $0 }) { return exit }
        let wake = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingOldest(1))
        seen.waiters.withLock { $0.append(wake.continuation) }
        // The exit may have landed between the first read and registering.
        if let exit = seen.exit.withLock({ $0 }) { wake.continuation.finish(); return exit }
        let timer = DemandTimer(owner: "cmux.remote-layer.doctor.exit")
        defer { timer.cancel() }
        timer.schedule(after: timeout) { wake.continuation.finish() }
        for await _ in wake.stream {}
        return seen.exit.withLock { $0 }
    }

    /// Names a handshake that got no answer: a crash, a closed channel, or a helper that stayed quiet.
    private func unanswered(afterReady: Bool, grace: Duration) async -> RemoteLayerHandshakeFailure {
        if let exit = await waitForExit(timeout: grace) { return .ended(exit) }
        if let reason = seen.close.withLock({ $0 }), reason != .closedHere { return .channelClosed(reason) }
        if afterReady { return .noContext }
        return seen.anything.withLock { $0 } ? .noReady : .silent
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

    func handshake(nanos: UInt64, grace: Duration = .milliseconds(250))
        async -> Result<RemoteLayerMessage.Ready, RemoteLayerHandshakeFailure> {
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
              let first = await receive(since: 0, until: deadline, matching: handshakeMessage) else {
            return .failure(await unanswered(afterReady: false, grace: grace))
        }
        guard case .ready(let ready) = first else { return .failure(.contextBeforeReady) }
        guard ready.version == 1 || ready.version == remoteLayerProtocolVersion else { return .failure(.version(ready.version)) }
        guard ready.pid == pid else { return .failure(.pid(ready.pid)) }
        // A version 2 helper draws only for a surface cmux opens, and sends that surface's context.
        if ready.version >= 2 {
            seen.surface.withLock { $0 = Self.surfaceID }
            let open = RemoteLayerMessage.SurfaceOpen(id: Self.surfaceID, geometry: hello.geometry, appearance: hello.appearance,
                                                      focus: .init(focused: hello.focused))
            guard channel.send(.surfaceOpen(open)) else { return .failure(await unanswered(afterReady: true, grace: grace)) }
        }
        guard let second = await receive(since: 0, until: deadline, matching: handshakeMessage) else {
            return .failure(await unanswered(afterReady: true, grace: grace))
        }
        guard case .context(let context) = second else { return .failure(.noContext) }
        guard context.id != 0 else { return .failure(.zeroContext) }
        return .success(ready)
    }

    /// The id of the one surface the doctor opens on a version 2 helper.
    static let surfaceID: RemoteLayerSurfaceID = "doctor"

    /// Sends a pane-scoped message: inside the surface's envelope once a version 2 helper has a surface.
    private func sendToSurface(_ message: RemoteLayerMessage) -> Bool {
        guard let id = seen.surface.withLock({ $0 }) else { return channel.send(message) }
        return channel.send(.surface(id: id, message: message))
    }

    func ping(_ seq: UInt64, after state: RemoteLayerMessage? = nil, nanos: UInt64) async -> Bool {
        if let state, !sendToSurface(state) { return false }
        let start = DispatchTime.now().uptimeNanoseconds
        guard sendToSurface(.ping(.init(seq: seq))) else { return false }
        return await receive(since: start, until: start + nanos) {
            if case .ack(let ack) = $0 { return ack.seq == seq }
            return false
        } != nil
    }

    func draw(width: Double, height: Double, id: UInt64, nanos: UInt64) async -> Bool {
        let start = DispatchTime.now().uptimeNanoseconds
        guard sendToSurface(.geometry(.init(width: width, height: height, screenX: 0, screenY: 0, scale: 1))) else { return false }
        let resized = await receive(since: start, until: start + nanos) {
            guard case .resized(let size) = $0 else { return false }
            return size.width == width && size.height == height && size.fence == nil
        }
        let requested = DispatchTime.now().uptimeNanoseconds
        guard resized != nil, sendToSurface(.snapshot(.init(id: id))) else { return false }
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
              sendToSurface(.geometry(.init(width: width, height: height, screenX: 0, screenY: 0, scale: 1, fence: number))) else {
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
