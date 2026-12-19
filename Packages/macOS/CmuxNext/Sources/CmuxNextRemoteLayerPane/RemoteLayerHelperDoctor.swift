import CmuxNextCompat
import CmuxNextWakeups
import CmuxRemoteLayerWire
import Darwin
import Foundation

/// One result from `cmux helper doctor`. Every check carries a repair hint so the
/// human output stays useful when a helper is incomplete.
public nonisolated struct RemoteLayerHelperDoctorCheck: Codable, Equatable, Sendable {
    public let name: String
    public let passed: Bool
    public let detail: String
    public let hint: String?

    public init(name: String, passed: Bool, detail: String, hint: String? = nil) {
        self.name = name
        self.passed = passed
        self.detail = detail
        self.hint = hint
    }

    var json: [String: Any] {
        ["name": name, "passed": passed, "detail": detail, "hint": hint ?? NSNull()]
    }
}

/// The complete result of a headless helper probe.
public nonisolated struct RemoteLayerHelperDoctorReport: Codable, Equatable, Sendable {
    public let path: String
    public let checks: [RemoteLayerHelperDoctorCheck]

    public init(path: String, checks: [RemoteLayerHelperDoctorCheck]) {
        self.path = path
        self.checks = checks
    }

    public var passed: Bool { checks.allSatisfy(\.passed) }

    var json: [String: Any] {
        ["path": path, "ok": passed, "checks": checks.map(\.json)]
    }
}

/// Runs the checks for a helper without creating a cmux pane or a window.
public enum RemoteLayerHelperDoctor {
    /// The probe leaves enough time for a cold AppKit helper while keeping a broken
    /// helper from holding the CLI forever.
    public static let handshakeTimeout: Duration = .seconds(10)
    public static let responseTimeout: Duration = .milliseconds(500)
    public static let idleSampleDuration: Duration = .seconds(2)
    public static let maxIdleCPUShare = 0.25
    public static let maxIdleMemoryBytes: UInt64 = 512 * 1024 * 1024

    /// Runs signature checks and, when possible, a complete protocol probe.
    @concurrent public nonisolated static func run(path: String) async -> RemoteLayerHelperDoctorReport {
        let path = (path as NSString).expandingTildeInPath
        var checks: [RemoteLayerHelperDoctorCheck] = []
        let code = RemoteLayerCode.file(path)
        let executable = RemoteLayerHelperLauncher.executable(for: path) != nil
        let signed: RemoteLayerCode?
        switch code {
        case .success(let value):
            signed = value
            checks.append(.init(name: "signature", passed: true,
                                detail: "signed as \(value.signer.identifier)", hint: nil))
            let intact = value.filesAreIntact()
            checks.append(.init(name: "seal", passed: value.sealed && intact,
                                detail: value.sealed && intact ? "sealed and all nested code is intact" :
                                    "the hardened runtime or nested code check is missing",
                                hint: value.sealed && intact ? nil :
                                    "Sign with the hardened runtime and library validation, then verify the bundle contents."))
            let access = value.statedAccess?.rawValue ?? "none"
            checks.append(.init(name: "stated_access", passed: true,
                                detail: "CMUXHelperAccess=\(access)", hint: nil))
        case .failure(let problem):
            signed = nil
            checks.append(.init(name: "signature", passed: false, detail: problem.description,
                                hint: "Sign the executable or app bundle with codesign before adding it to cmux."))
            checks.append(.init(name: "seal", passed: false, detail: "not checked because the signature is unavailable",
                                hint: "Sign with the hardened runtime and library validation."))
            checks.append(.init(name: "stated_access", passed: false, detail: "not checked because the signature is unavailable",
                                hint: "Add CMUXHelperAccess=see or control to the signed Info.plist, or leave it absent for none."))
        }

        guard executable, signed != nil else {
            let detail = executable ? "skipped because the signature is unavailable" : "not an executable or .app bundle"
            let hint = "Build an executable or .app with CmuxRemoteLayerKit and make its main target executable."
            for name in ["launch", "handshake", "ping", "drawing", "resize_fences", "focus_activation", "idle_resources", "quit"] {
                checks.append(.init(name: name, passed: false, detail: detail, hint: hint))
            }
            return .init(path: path, checks: checks)
        }

        let launcher = RemoteLayerHelperLauncher(running: RemoteLayerHelperPIDs())
        let handle: RemoteLayerHelperHandle
        do {
            handle = try await launcher.start(.launch(path: path, arguments: []))
            checks.append(.init(name: "launch", passed: true, detail: "started pid \(handle.pid)", hint: nil))
        } catch {
            checks.append(.init(name: "launch", passed: false, detail: "\(error)",
                                hint: "Run the helper directly and make sure it calls RemoteLayerHelper.run()."))
            for name in ["handshake", "ping", "drawing", "resize_fences", "focus_activation", "idle_resources", "quit"] {
                checks.append(.init(name: name, passed: false, detail: "skipped because the helper did not start",
                                    hint: "Fix the launch error first."))
            }
            return .init(path: path, checks: checks)
        }

        let probe = DoctorProbe(handle: handle)
        var stopped = false
        defer {
            probe.close()
            // `RemoteLayerHelperLauncher` owns the reaper. Only kill while its running set still
            // contains this pid, so a late cleanup cannot signal a recycled pid.
            if !stopped, launcher.running.current.contains(handle.pid) { Darwin.kill(handle.pid, SIGKILL) }
        }
        let launcherExit = ExitWaiter(launcher: launcher, pid: handle.pid)
        defer { launcherExit.cancel() }
        await probe.send(.hello(.init(geometry: .init(width: 320, height: 200, screenX: 0, screenY: 0, scale: 1),
                                  appearance: .init(dark: false, background: "#ffffff", foreground: "#000000", accent: "#007aff"),
                                  focused: true, active: true, canvas: false)))

        let handshake = await probe.handshake(timeout: handshakeTimeout)
        let ready = handshake.ready
        let context = handshake.context
        let readyDetails = probe.readyDetails
        checks.append(.init(name: "handshake", passed: ready && context,
                            detail: ready && context ? "hello → ready → context (\(readyDetails))" :
                                "timed out waiting for hello → ready → context",
                            hint: ready && context ? nil :
                                "Connect CMUX_REMOTE_LAYER_FD and send ready, then publish a non-zero context after drawing."))

        var nextSequence: UInt64 = 1
        let pingPassed = await probe.roundTrip(.ping(.init(seq: nextSequence)), sequence: nextSequence,
                                               timeout: responseTimeout)
        nextSequence += 1
        checks.append(.init(name: "ping", passed: pingPassed,
                            detail: pingPassed ? "ack received" : "no ack within 500 ms",
                            hint: pingPassed ? nil : "Keep the helper's event loop responsive and acknowledge ping.seq."))

        var drawingPassed = true
        var drawingDetail = ""
        let sizes: [(Double, Double)] = [(320, 200), (640, 360), (1280, 720)]
        for (width, height) in sizes {
            let before = probe.messageCount
            let sent = await probe.send(.geometry(.init(width: width, height: height, screenX: 0, screenY: 0, scale: 1)))
            let resized = sent && await probe.wait({ message in
                guard case .resized(let value) = message else { return false }
                return value.width == width && value.height == height
            }, timeout: responseTimeout, after: before)
            drawingPassed = drawingPassed && resized
            drawingDetail += "\(Int(width))×\(Int(height)) \(resized ? "ok" : "timed out"); "
        }
        checks.append(.init(name: "drawing", passed: drawingPassed, detail: drawingDetail,
                            hint: drawingPassed ? nil : "Handle every geometry, draw at the requested size, and send resized."))

        let outbox = probe.readyFenceInbox.flatMap { RemoteLayerFenceOutbox(service: $0, peer: handle.pid) }
        var fencePassed = outbox != nil
        var fenceDetail = outbox == nil ? "no usable fence inbox advertised; " : "fence inbox advertised; "
        for fence in 1...3 {
            let sentFence = outbox.flatMap { outbox in
                Self.sendFence(outbox, number: UInt64(fence))
            } ?? false
            let before = probe.messageCount
            let sent = sentFence && await probe.send(.geometry(.init(width: 320 + Double(fence * 16), height: 200 + Double(fence * 8),
                                                                     screenX: 0, screenY: 0, scale: 1, fence: UInt64(fence))))
            let answered = sent && await probe.wait({ message in
                switch message {
                case .resized(let value): return value.fence == UInt64(fence)
                case .fenceReleased(let value): return value.fence == UInt64(fence)
                default: return false
                }
            }, timeout: responseTimeout, after: before)
            fencePassed = fencePassed && answered
            fenceDetail += "fence \(fence) \(answered ? "ok" : "late"); "
        }
        checks.append(.init(name: "resize_fences", passed: fencePassed, detail: fenceDetail,
                            hint: fencePassed ? nil : "Advertise fenceInbox and answer each geometry with resized or fenceReleased before its deadline."))

        var statePassed = true
        for state in [RemoteLayerMessage.focus(.init(focused: false)), .focus(.init(focused: true)),
                      .activation(.init(active: false)), .activation(.init(active: true))] {
            let sent = await probe.send(state)
            statePassed = statePassed && sent
            let ping = await probe.roundTrip(.ping(.init(seq: nextSequence)), sequence: nextSequence, timeout: responseTimeout)
            nextSequence += 1
            statePassed = statePassed && ping
        }
        checks.append(.init(name: "focus_activation", passed: statePassed,
                            detail: statePassed ? "focus and activation transitions stayed responsive" : "a transition stopped the helper responding",
                            hint: statePassed ? nil : "Handle focus and activation on the helper's main run loop without blocking it."))

        let usageBefore = ProcessUsage.sample(handle.pid)
        try? await Task.sleep(for: idleSampleDuration)
        let usageAfter = ProcessUsage.sample(handle.pid)
        if let usageBefore, let usageAfter {
            let cpu = usageAfter.cpuShare(since: usageBefore)
            let memory = usageAfter.physFootprint
            let resourcesPassed = cpu <= maxIdleCPUShare && memory <= maxIdleMemoryBytes
            checks.append(.init(name: "idle_resources", passed: resourcesPassed,
                                detail: String(format: "cpu %.1f%%, memory %.1f MiB", cpu * 100, Double(memory) / 1_048_576),
                                hint: resourcesPassed ? nil :
                                    "Avoid polling and retain fewer layers while idle; move work off the helper's idle path."))
        } else {
            checks.append(.init(name: "idle_resources", passed: false, detail: "could not sample the helper process",
                                hint: "Keep the helper alive while idle so cmux can measure its resource use."))
        }

        await probe.send(.quit)
        var exited = await launcherExit.wait(timeout: responseTimeout)
        if exited == nil {
            if launcher.running.current.contains(handle.pid) { Darwin.kill(handle.pid, SIGKILL) }
            exited = await launcherExit.wait(timeout: responseTimeout)
        }
        stopped = exited != nil
        checks.append(.init(name: "quit", passed: exited?.isClean == true,
                            detail: exited?.description ?? "helper did not exit within 500 ms",
                            hint: exited?.isClean == true ? nil : "Close the protocol socket and exit cleanly when cmux sends quit."))
        return .init(path: path, checks: checks)
    }

    /// Resolves an added helper name or id before calling `run(path:)`.
    @MainActor public static func run(query: String, approvals: RemoteLayerHelperApprovals) async -> RemoteLayerHelperDoctorReport {
        let path = RemoteLayerHelperApprovals.find(query, in: await approvals.all())?.path
            ?? (query as NSString).expandingTildeInPath
        return await run(path: path)
    }

    private final class DoctorProbe: @unchecked Sendable {
        private let state = Mutex<[RemoteLayerMessage]>([])
        private let channel: RemoteLayerChannel

        init(handle: RemoteLayerHelperHandle) {
            channel = RemoteLayerChannel(fd: handle.fd, queue: DispatchQueue(label: "cmux.remote-layer.doctor"),
                                         onMessage: { [state] message in state.withLock { $0.append(message) } },
                                         onClose: { _ in })
        }

        var messages: [RemoteLayerMessage] { state.withLock { $0 } }
        var messageCount: Int { state.withLock { $0.count } }

        var readyDetails: String {
            guard let ready = readyMessage else { return "no ready" }
            return ready.fenceInbox == nil ? "ready" : "ready with fence inbox"
        }

        var readyFenceInbox: String? { readyMessage?.fenceInbox }

        private var readyMessage: RemoteLayerMessage.Ready? {
            messages.compactMap { message -> RemoteLayerMessage.Ready? in
                if case .ready(let value) = message { return value }
                return nil
            }.first
        }

        @discardableResult func send(_ message: RemoteLayerMessage) async -> Bool { channel.send(message) }

        func wait(_ predicate: @escaping @Sendable (RemoteLayerMessage) -> Bool, timeout: Duration, after: Int = 0) async -> Bool {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                if messages.dropFirst(after).contains(where: predicate) { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return messages.dropFirst(after).contains(where: predicate)
        }

        func handshake(timeout: Duration) async -> (ready: Bool, context: Bool) {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                let current = messages
                let ready = current.contains { if case .ready = $0 { return true }; return false }
                let context = current.contains { if case .context(let value) = $0 { return value.id != 0 }; return false }
                if ready && context { return (true, true) }
                try? await Task.sleep(for: .milliseconds(10))
            }
            let current = messages
            return (
                current.contains { if case .ready = $0 { return true }; return false },
                current.contains { if case .context(let value) = $0 { return value.id != 0 }; return false }
            )
        }

        func roundTrip(_ message: RemoteLayerMessage, sequence: UInt64, timeout: Duration) async -> Bool {
            let before = messageCount
            guard await send(message) else { return false }
            return await wait({ message in
                if case .ack(let ack) = message { return ack.seq >= sequence }
                return false
            }, timeout: timeout, after: before)
        }

        func close() { channel.close() }
    }

    private static func sendFence(_ outbox: RemoteLayerFenceOutbox, number: UInt64) -> Bool {
        var port: mach_port_t = MACH_PORT_NULL
        guard mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &port) == KERN_SUCCESS else { return false }
        guard mach_port_insert_right(mach_task_self_, port, port, mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND)) == KERN_SUCCESS else {
            mach_port_mod_refs(mach_task_self_, port, MACH_PORT_RIGHT_RECEIVE, -1)
            return false
        }
        let deadline = DispatchTime.now().uptimeNanoseconds + 100_000_000
        let sent = outbox.send(port, number: number, deadline: deadline)
        mach_port_mod_refs(mach_task_self_, port, MACH_PORT_RIGHT_RECEIVE, -1)
        return sent
    }

    private final class ExitWaiter: @unchecked Sendable {
        private let continuation: AsyncStream<RemoteLayerHelperExit>.Continuation
        private let stream: AsyncStream<RemoteLayerHelperExit>

        init(launcher: RemoteLayerHelperLauncher, pid: pid_t) {
            (stream, continuation) = AsyncStream.makeStream(of: RemoteLayerHelperExit.self,
                                                            bufferingPolicy: .bufferingNewest(1))
            launcher.watchExit(of: pid) { [continuation] exit in
                continuation.yield(exit)
                continuation.finish()
            }
        }

        func wait(timeout: Duration) async -> RemoteLayerHelperExit? {
            await withTaskGroup(of: RemoteLayerHelperExit?.self) { group in
                group.addTask { [stream] in
                    for await exit in stream { return exit }
                    return nil
                }
                group.addTask {
                    try? await Task.sleep(for: timeout)
                    return nil
                }
                let result = await group.next() ?? nil
                group.cancelAll()
                return result
            }
        }

        func cancel() { continuation.finish() }
    }
}
