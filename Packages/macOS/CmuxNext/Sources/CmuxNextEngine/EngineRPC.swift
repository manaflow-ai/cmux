public import Foundation
import os

nonisolated private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "engine.rpc")

/// A failed engine call, in the engine's own words (its tagged error's `message`).
public nonisolated struct EngineCallFailure: Error, Sendable, Equatable, CustomStringConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// The app's own RPC link to the engine: Effect RPC over the engine's WebSocket
/// (`/ws?orchestrationProtocol=2`), one JSON message per text frame, as the engine page and the
/// Chief (optchat-chief `engine_port/wire.rs`) speak it.
///
/// - client to engine: `Request {id, tag, payload, headers}`, `Ack {requestId}` after every
///   `Chunk` of a stream (the engine holds the next chunk until it), `Interrupt {requestId}`, `Ping`.
/// - engine to client: `Chunk {requestId, values}`, `Exit {requestId, exit}`, `Defect`, `Pong`.
///
/// Native actions (rename, pin, stop, answer an approval) and the app's thread watch use it; the
/// page keeps its own sockets through ``EngineBridge``. The bearer comes from ``EngineService`` (the
/// one exchange the app makes), so the link never makes the engine drop the page's or the Chief's
/// token. The link connects on the first call and again after it drops; a call in flight when it
/// drops fails, and a stream ends with the error (its owner subscribes again).
///
/// ```swift
/// let rpc = EngineRPC(source: engine)
/// try await rpc.dispatch(EngineThreadCommand.rename(thread: id, title: "Fix login"))
/// for try await item in await rpc.subscribe("orchestration.subscribeShell", EngineEmptyPayload()) { ... }
/// ```
public actor EngineRPC {
    public nonisolated let source: any EngineConnectionSource
    private let session: URLSession
    private let clock: any Clock<Duration>

    /// The longest wait for a unary call's answer.
    public nonisolated static let callTimeout: Duration = .seconds(60)
    /// A ping when the link has sent nothing for this long (the engine pongs every 20 s on its own).
    nonisolated static let pingEvery: Duration = .seconds(15)
    /// The largest frame either way.
    nonisolated static let frameLimit = 32 << 20

    private enum Pending {
        case unary(CheckedContinuation<Data, any Error>)
        case stream(AsyncThrowingStream<Data, any Error>.Continuation)
    }

    private var task: URLSessionWebSocketTask?
    private var generation = 0
    private var connecting: Task<Void, any Error>?
    private var pending: [String: Pending] = [:]
    private var nextID = 1
    private var refreshBearer = false
    private var receiver: Task<Void, Never>?
    private var pinger: Task<Void, Never>?

    /// - Parameters:
    ///   - source: The engine and its bearer (``EngineService``).
    ///   - session: Carries the socket; an ephemeral session without cookies or proxy by default.
    ///   - clock: Times the keepalive pings (a test passes its own).
    public init(source: any EngineConnectionSource, session: URLSession = EngineService.makeSession(),
                clock: any Clock<Duration> = ContinuousClock()) {
        self.source = source
        self.session = session
        self.clock = clock
    }

    // MARK: - Calls

    /// One unary call: `tag` with `payload`; its success value as JSON.
    public func call(_ tag: String, _ payload: some Encodable & Sendable) async throws -> Data {
        let frame = try await request(tag, payload)
        let id = frame.id
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, any Error>) in
                pending[id] = .unary(continuation)
                send(frame.text, failing: id)
                armTimeout(id)
            }
        } onCancel: {
            // task-owner: one hop onto the link to end the call
            Task { await self.interrupt(id, error: CancellationError()) }
        }
    }

    /// One unary call whose answer decodes as `R`.
    public func call<R: Decodable & Sendable>(_ tag: String, _ payload: some Encodable & Sendable, as type: R.Type) async throws -> R {
        try JSONDecoder().decode(R.self, from: await call(tag, payload))
    }

    /// An `orchestration.dispatchCommand` with `command` (it carries its own fresh `commandId`).
    public func dispatch(_ command: some Encodable & Sendable) async throws {
        _ = try await call("orchestration.dispatchCommand", command)
    }

    /// A stream call: each value of each chunk, in order, as JSON. The stream ends with the call's
    /// exit (an error for a failure or a dropped link); ending the stream interrupts the call.
    public func subscribe(_ tag: String, _ payload: some Encodable & Sendable) async throws -> AsyncThrowingStream<Data, any Error> {
        let frame = try await request(tag, payload)
        let id = frame.id
        let (stream, continuation) = AsyncThrowingStream<Data, any Error>.makeStream(bufferingPolicy: .unbounded)
        pending[id] = .stream(continuation)
        continuation.onTermination = { termination in
            guard case .cancelled = termination else { return }
            // task-owner: one hop onto the link to interrupt the dropped stream
            Task { await self.interrupt(id, error: nil) }
        }
        send(frame.text, failing: id)
        return stream
    }

    /// Closes the link; every call in flight fails.
    public func close() {
        drop(generation: generation, why: "closed by the app")
    }

    // MARK: - Frames

    private struct RequestFrame<Payload: Encodable>: Encodable {
        let _tag = "Request"
        let id: String
        let tag: String
        let payload: Payload
        let headers: [String] = []
    }

    /// A connected link and the request frame for `tag`.
    private func request(_ tag: String, _ payload: some Encodable) async throws -> (id: String, text: String) {
        try await connect()
        let id = String(nextID)
        nextID += 1
        let data = try JSONEncoder().encode(RequestFrame(id: id, tag: tag, payload: payload))
        return (id, String(decoding: data, as: UTF8.self))
    }

    private func send(_ text: String, failing id: String?) {
        guard let task else {
            if let id { finish(id, .failure(EngineCallFailure("the engine link is closed"))) }
            return
        }
        let current = generation
        task.send(.string(text)) { error in
            guard let error else { return }
            // task-owner: one hop onto the link to fail the call whose frame did not go out
            Task { await self.sendFailed(id: id, generation: current, error: error) }
        }
    }

    private func sendFailed(id: String?, generation failed: Int, error: any Error) {
        if let id { finish(id, .failure(EngineCallFailure("the engine link failed: \(error.localizedDescription)"))) }
        drop(generation: failed, why: "send failed")
    }

    private func armTimeout(_ id: String) {
        let clock = clock
        // task-owner: one bounded wait per unary call; it does nothing once the call answered
        Task { [weak self] in
            // wakeup-allow: the call's deadline (callTimeout), on the injected clock
            try? await clock.sleep(for: Self.callTimeout)
            await self?.timedOut(id)
        }
    }

    private func timedOut(_ id: String) {
        guard case .unary = pending[id] else { return }
        interrupt(id, error: EngineCallFailure("the engine did not answer in \(Self.callTimeout)"))
    }

    private func interrupt(_ id: String, error: (any Error)?) {
        guard pending[id] != nil else { return }
        if let error { finish(id, .failure(error)) } else { pending[id] = nil }
        send(#"{"_tag":"Interrupt","requestId":"\#(id)"}"#, failing: nil)
    }

    private func finish(_ id: String, _ result: Result<Data, any Error>) {
        switch pending.removeValue(forKey: id) {
        case .unary(let continuation): continuation.resume(with: result)
        case .stream(let continuation):
            switch result {
            case .success: continuation.finish()
            case .failure(let error): continuation.finish(throwing: error)
            }
        case nil: break
        }
    }

    // MARK: - Link

    private func connect() async throws {
        if task != nil { return }
        if let connecting { return try await connecting.value }
        let attempt = Task { try await self.open() }
        connecting = attempt
        defer { connecting = nil }
        try await attempt.value
    }

    private func open() async throws {
        let endpoint = try await source.ready()
        let bearer = try await source.bearer(refresh: refreshBearer)
        refreshBearer = false
        guard let url = URL(string: "ws?orchestrationProtocol=2", relativeTo: endpoint.wsBase)?.absoluteURL else {
            throw EngineCallFailure("the engine address is not usable")
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        let socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = Self.frameLimit
        generation += 1
        let current = generation
        task = socket
        socket.resume()
        receiver = Task { [weak self] in await self?.read(socket, generation: current) }
        pinger = Task { [weak self] in await self?.keepAlive(generation: current) }
        logger.info("engine link open (port \(endpoint.port, privacy: .public))")
    }

    private func read(_ socket: URLSessionWebSocketTask, generation reading: Int) async {
        while true {
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await socket.receive()
            } catch {
                // A refused upgrade (the engine restarted, the bearer is stale) gets a new exchange next time.
                if (socket.response as? HTTPURLResponse)?.statusCode == 401 { refreshBearer = true }
                drop(generation: reading, why: error.localizedDescription)
                return
            }
            guard reading == generation else { return }
            switch message {
            case .string(let text): received(Data(text.utf8))
            case .data(let data): received(data)
            @unknown default: break
            }
        }
    }

    private func keepAlive(generation pinging: Int) async {
        let clock = clock
        while pinging == generation, task != nil {
            // wakeup-allow: the link's keepalive interval (pingEvery), on the injected clock; ends with the link
            do { try await clock.sleep(for: Self.pingEvery) } catch { return }
            guard pinging == generation else { return }
            send(#"{"_tag":"Ping"}"#, failing: nil)
        }
    }

    /// Ends link `ended` (a newer one is untouched): every call in flight fails with `why`.
    private func drop(generation ended: Int, why: String) {
        guard ended == generation, let socket = task else { return }
        task = nil
        socket.cancel(with: .normalClosure, reason: nil)
        receiver?.cancel()
        pinger?.cancel()
        receiver = nil
        pinger = nil
        let calls = pending
        pending.removeAll()
        let failure = EngineCallFailure("the engine link closed: \(why)")
        for (_, call) in calls {
            switch call {
            case .unary(let continuation): continuation.resume(throwing: failure)
            case .stream(let continuation): continuation.finish(throwing: failure)
            }
        }
        logger.info("engine link closed: \(why, privacy: .public)")
    }

    private func received(_ data: Data) {
        guard let parsed = try? JSONSerialization.jsonObject(with: data) else {
            return drop(generation: generation, why: "unreadable frame")
        }
        let messages = (parsed as? [Any]) ?? [parsed]
        for case let message as [String: Any] in messages {
            handle(message)
        }
    }

    private func handle(_ message: [String: Any]) {
        switch message["_tag"] as? String {
        case "Chunk":
            guard let id = Self.requestID(message) else { return }
            if case .stream(let continuation) = pending[id] {
                for value in message["values"] as? [Any] ?? [] {
                    if let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]) {
                        continuation.yield(data)
                    }
                }
            }
            // Every chunk is acked, even one of a dropped call, so the engine's stream never stalls.
            send(#"{"_tag":"Ack","requestId":"\#(id)"}"#, failing: nil)
        case "Exit":
            guard let id = Self.requestID(message) else { return }
            finish(id, Self.exitResult(message["exit"]))
        case "Defect":
            let text = Self.failureText(message["defect"])
            let calls = pending
            pending.removeAll()
            for (_, call) in calls {
                switch call {
                case .unary(let continuation): continuation.resume(throwing: EngineCallFailure("engine defect: \(text)"))
                case .stream(let continuation): continuation.finish(throwing: EngineCallFailure("engine defect: \(text)"))
                }
            }
        default:
            break // Pong, a server-originated Request, ClientProtocolError: nothing to do.
        }
    }

    nonisolated static func requestID(_ message: [String: Any]) -> String? {
        switch message["requestId"] {
        case let id as String: id
        case let id as NSNumber: id.stringValue
        default: nil
        }
    }

    /// An encoded Exit: its success value as JSON, else its failure's words.
    nonisolated static func exitResult(_ exit: Any?) -> Result<Data, any Error> {
        guard let exit = exit as? [String: Any] else { return .failure(EngineCallFailure("the engine answered no exit")) }
        if exit["_tag"] as? String == "Success" {
            let value = exit["value"] ?? NSNull()
            let data = (try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])) ?? Data("null".utf8)
            return .success(data)
        }
        let causes = (exit["cause"] as? [Any]) ?? []
        let words = causes.map { cause -> String in
            guard let cause = cause as? [String: Any] else { return failureText(cause) }
            switch cause["_tag"] as? String {
            case "Fail": return failureText(cause["error"])
            case "Die": return "defect: \(failureText(cause["defect"]))"
            case "Interrupt": return "interrupted"
            default: return failureText(cause)
            }
        }.filter { !$0.isEmpty }.joined(separator: "; ")
        return .failure(EngineCallFailure(words.isEmpty ? "failed" : words))
    }

    /// A tagged error's words: its `message`, else its tag.
    nonisolated static func failureText(_ error: Any?) -> String {
        switch error {
        case let text as String: return text
        case let object as [String: Any]:
            if let message = object["message"] as? String { return message }
            if let tag = object["_tag"] as? String { return tag }
            return ""
        default: return ""
        }
    }
}

/// An RPC payload with no fields (`{}`).
public nonisolated struct EngineEmptyPayload: Encodable, Sendable {
    public init() {}
}
