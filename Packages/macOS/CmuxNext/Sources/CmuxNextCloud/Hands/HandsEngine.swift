import CmuxNextCompat
import CmuxNextDaemon
import Darwin
import Foundation

/// The bundled `cmux cloud hands` engine (cmux-tui `cli/cloud_hands.rs`, rules in
/// `cmux_cloud_wire::hands`): it follows the owner's user socket, reads the waiting requests,
/// calls the hand routes and builds every text the app signs. This type only carries JSON lines:
/// commands to the child's stdin, events from its stdout. One child serves the app's whole life;
/// the app's exit closes its stdin, which ends it.
@MainActor
final class HandsEngine {
    /// Why a call gave no answer: the engine's own refusal (`kind`, `status`, `code`, `message`),
    /// or no engine at all.
    struct Refusal: Error, Sendable, Equatable {
        var kind: String
        var status: Int?
        var code: String?
        var message: String
    }

    private let cli: BundledExecutable
    private var process: Process?
    private var input: FileHandle?
    private var launching = false
    /// Lines written before the child runs, in order.
    private var outbox: [Data] = []
    private var waiting: [UInt64: CheckedContinuation<Result<Data, Refusal>, Never>] = [:]
    private var nextID: UInt64 = 0
    /// The most stdout lines that wait for the main actor.
    private nonisolated static let lineBuffer = 4096
    private var reader: Task<Void, Never>?
    /// Writes off the main thread: a child that stalls never blocks it.
    private let writes = DispatchQueue(label: "cmux.cloud.hands.stdin", qos: .userInitiated)

    /// Each event line but `reply` (`token`, `hands`, `pending`, `settled`, `log`).
    var onEvent: ((_ event: String, _ object: [String: Any]) -> Void)?
    /// The child ended (crash or quit): nothing it reported stands.
    var onExit: (() -> Void)?

    init(cli: BundledExecutable) { self.cli = cli }

    /// Sends one command (`t`), starting the child first when it is not running.
    func send(_ command: [String: Any]) {
        guard var data = JSONCoders.jsonData(foundation: command, fragmentsAllowed: false) else { return }
        data.append(0x0A)
        if let input {
            writes.async { try? input.write(contentsOf: data) }
            return
        }
        outbox.append(data)
        launch()
    }

    /// One `call`: its `value` as JSON bytes, decoded as `Reply`.
    func call<Reply: Decodable>(_ op: String, _ params: [String: Any] = [:], as: Reply.Type = Reply.self) async throws -> Reply {
        nextID += 1
        let id = nextID
        var command = params
        (command["t"], command["id"], command["op"]) = ("call", id, op)
        let answer = await withCheckedContinuation { continuation in
            waiting[id] = continuation
            send(command)
        }
        switch answer {
        case let .success(data):
            do { return try JSONCoders.decode(Reply.self, from: data) } catch { throw Refusal(kind: "decoding", message: "\(op): \(error)") }
        case let .failure(refusal):
            throw refusal
        }
    }

    private nonisolated enum IncomingLine: Sendable {
        case replySuccess(id: UInt64, data: Data)
        case replyFailure(id: UInt64, refusal: Refusal)
        case event(String)

        static func parse(_ line: String) -> IncomingLine? {
            // Fast pre-check: non-reply events skip pipe-queue parsing so they are never decoded twice.
            guard line.contains(#""event":"reply""#) || line.contains(#""event": "reply""#) else {
                return .event(line)
            }
            guard let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let event = object["event"] as? String else { return nil }
            guard event == "reply" else { return .event(line) }
            guard let id = (object["id"] as? NSNumber)?.uint64Value else { return nil }
            if object["ok"] as? Bool == true {
                let value = object["value"] ?? NSNull()
                let data = (try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed)) ?? Data("null".utf8)
                return .replySuccess(id: id, data: data)
            }
            let error = object["error"] as? [String: Any] ?? [:]
            return .replyFailure(id: id, refusal: Refusal(
                kind: error["kind"] as? String ?? "transport",
                status: error["status"] as? Int,
                code: error["code"] as? String,
                message: error["message"] as? String ?? ""
            ))
        }
    }

    private nonisolated struct Started: Sendable {
        let process: Process
        let writer: FileHandle
        let lines: AsyncStream<IncomingLine>
    }

    private func launch() {
        guard !launching, process == nil else { return }
        launching = true
        // task-owner: HandsEngine.launch: one start of the child; it ends when the child runs or cannot.
        Task { [weak self] in
            let binary = await self?.cli.resolve()
            let started = if let binary { try? await Self.spawn(binary) } else { nil as Started? }
            guard let self else {
                if let started {
                    if started.process.isRunning { started.process.terminate() }
                    try? started.writer.close()
                }
                return
            }
            self.launching = false
            guard let started else {
                self.ended()
                return
            }
            (self.process, self.input) = (started.process, started.writer)
            // task-owner: HandsEngine.launch: reads the child's stdout until it ends (the child exited).
            self.reader = Task { [weak self] in
                for await line in started.lines { await self?.handle(line) }
                self?.ended()
            }
            let lines = self.outbox
            self.outbox = []
            if let input = self.input { self.writes.async { for line in lines { try? input.write(contentsOf: line) } } }
        }
    }

    /// Spawns the child process off the main actor so posix_spawn and pipe setup never stall UI frames.
    @concurrent private nonisolated static func spawn(_ binary: URL) async throws -> Started {
        let process = Process()
        process.executableURL = binary
        process.arguments = ["cloud", "hands"]
        let stdin = Pipe(), stdout = Pipe()
        let reader = stdin.fileHandleForReading, writer = stdin.fileHandleForWriting
        // Close-on-exec: no other child inherits the engine's stdin; a write to an engine that
        // exited fails (EPIPE) and never raises SIGPIPE in the app.
        _ = fcntl(reader.fileDescriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(writer.fileDescriptor, F_SETFD, FD_CLOEXEC)
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.standardInput = reader
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        // Overflow: a main actor that fell this far behind ends the stream, so the engine ends and
        // starts again with a fresh read, never with a dropped event.
        let (lines, continuation) = AsyncStream.makeStream(of: IncomingLine.self, bufferingPolicy: .bufferingOldest(Self.lineBuffer))
        let splitter = LineSplitter()
        stdout.fileHandleForReading.readabilityHandler = { handle in
            // concurrency-allow: readabilityHandler runs on Foundation's pipe queue, never main; data is ready.
            switch handle.readReady() {
            case .bytes(let data):
                for raw in splitter.append(data) {
                    guard let parsed = IncomingLine.parse(raw) else { continue }
                    if case .dropped = continuation.yield(parsed) {
                        // Closed, not only unread: the engine's next write fails (EPIPE) and it exits, where a
                        // pipe left open would fill and hold it in that write for good.
                        handle.readabilityHandler = nil
                        try? handle.close()
                        continuation.finish()
                        return
                    }
                }
            case .retry: return
            case .end: handle.readabilityHandler = nil; try? handle.close(); continuation.finish()
            }
        }
        let output = stdout.fileHandleForReading
        process.terminationHandler = { _ in ChildOutputEnds.closeAfterExit(reading: [output]) { continuation.finish() } }
        do {
            OpenDescriptors.noteBudgetSoon(launching: process)  // every child launch: a leak shows in the log as it passes the bound
            try process.run()
        } catch {
            process.terminationHandler = nil
            ChildOutputEnds.closeNow(reading: [output, reader], writing: [stdout.fileHandleForWriting, writer])
            continuation.finish()
            throw error
        }
        try? reader.close()
        return Started(process: process, writer: writer, lines: lines)
    }

    private func handle(_ line: IncomingLine) async {
        switch line {
        case let .replySuccess(id, data):
            waiting.removeValue(forKey: id)?.resume(returning: .success(data))
        case let .replyFailure(id, refusal):
            waiting.removeValue(forKey: id)?.resume(returning: .failure(refusal))
        case let .event(raw):
            guard let object = await JSONCoders.decodeObjectOffMain(Data(raw.utf8)),
                  !Task.isCancelled,
                  let event = object["event"] as? String else { return }
            onEvent?(event, object)
        }
    }

    private func ended() {
        if let process, process.isRunning { process.terminate() }
        (process, input, reader, outbox) = (nil, nil, nil, [])
        let failed = waiting
        waiting = [:]
        for waiter in failed.values { waiter.resume(returning: .failure(Refusal(kind: "transport", message: "the hands engine is not running"))) }
        onExit?()
    }
}
