import CmuxEgress
public import Foundation
import Network

/// Why a file the person dropped into a chat whose agent runs on an ssh peer (acpmux peering, a
/// chat named `huge-blue/<name>`) did not reach that machine (``AgentPaneHostProviding/putFile(sessionId:name:data:)``).
public nonisolated enum AgentPaneFilePutFailure: Error, Equatable, Sendable {
    /// This Mac's acpmux or the peer's takes no files (a build from before `_acpmux/file_put`), or
    /// the host has no acpmux: the chat takes no uploads and the composer keeps its own note.
    case unsupported
    /// The peer refused the file as too large (`filePut.tooLarge`); this Mac sets no size limit.
    case tooLarge
    /// An organization keeps files on this Mac (`policy.fileTransfer`).
    case turnedOff
    /// No answer, a refusal, or a write that failed on the peer.
    case failed

    /// The failure an acpmux call threw: an older daemon, or a peer it refused for that
    /// (`filePut.unsupported`, JSON-RPC "Method not found"), is ``unsupported``.
    public init(_ error: any Error) {
        if let failure = error as? Self {
            self = failure
        } else if let failure = error as? AcpmuxStatusClient.Failure, case .unsupportedFeature = failure {
            self = .unsupported
        } else if let refusal = error as? AcpmuxRPCError {
            self = refusal.isMethodMissing || refusal.name == "filePut.unsupported" ? .unsupported
                : refusal.name == "filePut.tooLarge" ? .tooLarge
                : refusal.name == "policy.fileTransfer" ? .turnedOff : .failed
        } else {
            self = .failed
        }
    }
}

/// One persistent Unix socket whose individual I/O steps each carry an idle deadline so large
/// transfers over slow links never hit a whole-file elapsed cap while hung peers still time out.
private nonisolated struct DeadlineRPCTransport: AcpmuxRPCTransport {
    let connection: NWConnection
    let deadline: Duration

    func start() async throws {
        try await withAgentPaneDeadline(deadline, label: "acpmux file_put", onTimeout: { connection.cancel() }) {
            try await AcpmuxStatusClient.start(connection)
        }
    }

    func send(_ data: Data) async throws {
        try await withAgentPaneDeadline(deadline, label: "acpmux file_put", onTimeout: { connection.cancel() }) {
            try await AcpmuxStatusClient.send(data, on: connection)
        }
    }

    func receive() async throws -> Data? {
        try await withAgentPaneDeadline(deadline, label: "acpmux file_put", onTimeout: { connection.cancel() }) {
            try await AcpmuxStatusClient.receive(on: connection)
        }
    }
}

private nonisolated enum FilePutSource {
    case data(Data)
    case file(URL)
}

extension AcpmuxStatusClient {
    /// The `initialize` feature of an acpmux that takes `_acpmux/file_put` (acpmux
    /// `hub/file_uploads.rs`); one without it is never sent the bytes.
    nonisolated static let filePutFeature = "filePut"
    nonisolated static let filePutMethod = "_acpmux/file_put"
    nonisolated static let filePutChunksFeature = "filePutChunks"
    /// `initialize` feature of an acpmux that takes a window of in-flight chunks and a finish right
    /// behind them (`hub/file_uploads/window.rs`).
    nonisolated static let filePutWindowFeature = "filePutWindow"
    nonisolated static let filePutWindowChunks = 8
    nonisolated static let filePutBeginMethod = "_acpmux/file_put_begin"
    nonisolated static let filePutChunkMethod = "_acpmux/file_put_chunk"
    nonisolated static let filePutFinishMethod = "_acpmux/file_put_finish"
    nonisolated static let filePutCancelMethod = "_acpmux/file_put_cancel"
    nonisolated static let legacyFilePutBytes = 10 * 1024 * 1024
    nonisolated static let filePutChunkBytes = 512 * 1024

    /// `_acpmux/file_put {sessionId, fileName, data}` on this Mac's acpmux, which saves the file on the
    /// machine that runs session `sessionId` (a peer's chat goes to that peer) and answers its path
    /// there. Throws ``AgentPaneFilePutFailure``.
    @concurrent static func putFile(socketPath: String, sessionId: String, name: String, data: Data,
                                    deadline: Duration = .seconds(120)) async throws -> String {
        if data.count <= legacyFilePutBytes {
            return try await putFile(sessionId: sessionId, name: name, data: data) { params in
                try await call(socketPath: socketPath, method: filePutMethod, params: params, deadline: deadline,
                               detailed: true, requiredFeature: filePutFeature)
            }
        }
        return try await putFileStreamed(socketPath: socketPath, sessionId: sessionId, name: name,
                                         size: data.count, source: .data(data), deadline: deadline)
    }

    /// Streams a staged peer file without loading its whole contents into memory.
    @concurrent static func putFile(socketPath: String, sessionId: String, name: String, file: URL,
                                    deadline: Duration = .seconds(120)) async throws -> String {
        let size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.intValue ?? 0
        if size <= legacyFilePutBytes {
            return try await putFile(socketPath: socketPath, sessionId: sessionId, name: name,
                                     data: try Data(contentsOf: file), deadline: deadline)
        }
        return try await putFileStreamed(socketPath: socketPath, sessionId: sessionId, name: name,
                                         size: size, source: .file(file), deadline: deadline)
    }

    /// ``putFile(socketPath:sessionId:name:data:deadline:)`` with `send`, which runs the request.
    static func putFile(sessionId: String, name: String, data: Data,
                        send: @Sendable (_ params: [String: any Sendable]) async throws -> [String: Any]) async throws -> String {
        let result: [String: Any]
        do {
            result = try await send(["sessionId": sessionId, "fileName": name, "data": data.base64EncodedString()])
        } catch {
            throw AgentPaneFilePutFailure(error)
        }
        guard let path = result["path"] as? String, !path.isEmpty else { throw AgentPaneFilePutFailure.failed }
        return path
    }

    /// Streams a larger upload over begin/chunk/finish requests. Each request is a fresh bounded
    /// exchange, so a peer WebSocket never receives the entire base64 file in one frame.
    static func putFileChunked(sessionId: String, name: String, data: Data,
                               send: @escaping @Sendable (_ method: String, _ params: [String: any Sendable]) async throws -> [String: Any]) async throws -> String {
        var upload: String?
        let started: [String: Any]
        do {
            started = try await send(filePutBeginMethod, ["sessionId": sessionId, "fileName": name, "size": data.count])
            guard let id = started["uploadId"] as? String, !id.isEmpty else { throw AgentPaneFilePutFailure.failed }
            upload = id
            var offset = 0
            while offset < data.count {
                let end = min(offset + filePutChunkBytes, data.count)
                let piece = data[offset..<end]
                let answer = try await send(filePutChunkMethod, ["sessionId": sessionId, "uploadId": upload,
                                                                  "offset": offset, "data": Data(piece).base64EncodedString()])
                guard let next = answer["offset"] as? NSNumber, next.intValue == end else { throw AgentPaneFilePutFailure.failed }
                offset = end
            }
            let finished = try await send(filePutFinishMethod, ["sessionId": sessionId, "uploadId": upload,
                                                                 "fileName": name, "size": data.count])
            guard let path = finished["path"] as? String, !path.isEmpty else { throw AgentPaneFilePutFailure.failed }
            return path
        } catch {
            if let upload { await cancelStaged(upload, sessionId: sessionId, send: send) }
            if let failure = error as? AgentPaneFilePutFailure { throw failure }
            throw AgentPaneFilePutFailure(error)
        }
    }

    /// Streams a chunked upload over a single reused transport: one `initialize` handshake, one
    /// `_acpmux/file_put_begin`, a sliding window of up to ``filePutWindowChunks`` in-flight chunks
    /// when the daemon advertises ``filePutWindowFeature`` (otherwise 1), and `_acpmux/file_put_finish`
    /// right behind the last chunk with `chunksInFlight: true` when chunks remain in flight.
    nonisolated static func putFileStreamed(
        sessionId: String, name: String, data: Data, transport: any AcpmuxRPCTransport,
        chunkBytes: Int = filePutChunkBytes, limit: Int = 1 << 20, forceWindow: Int? = nil,
        cancel: (@Sendable (_ uploadId: String) async -> Void)? = nil) async throws -> String {
        do {
            return try await streamOnce(sessionId: sessionId, name: name, size: data.count, source: .data(data),
                                        transport: transport, chunkBytes: chunkBytes, limit: limit,
                                        forceWindow: forceWindow, cancel: cancel)
        } catch let failure as AgentPaneFilePutFailure {
            throw failure
        } catch {
            throw AgentPaneFilePutFailure(error)
        }
    }

    private nonisolated static func putFileStreamed(
        socketPath: String, sessionId: String, name: String, size: Int, source: FilePutSource, deadline: Duration) async throws -> String {
        let cancel: @Sendable (String) async -> Void = { uploadId in
            await cancelStaged(uploadId, sessionId: sessionId) { method, params in
                try await call(socketPath: socketPath, method: method, params: params, deadline: deadline,
                               detailed: true, requiredFeature: filePutChunksFeature)
            }
        }
        for forceWindow in [nil as Int?, 1] {
            let connection = CmuxEgress.connection(to: try unixEndpoint(socketPath), using: .tcp,
                                                   site: "CmuxNextAgentPane.AcpmuxStatusClient")
            defer { connection.cancel() }
            let transport = DeadlineRPCTransport(connection: connection, deadline: deadline)
            do {
                return try await streamOnce(sessionId: sessionId, name: name, size: size, source: source,
                                            transport: transport, forceWindow: forceWindow, cancel: cancel)
            } catch let refusal as AcpmuxRPCError where forceWindow == nil
                && (refusal.name == "upload.offset" || refusal.name == "upload.incomplete") {
                // A local daemon with `filePutWindow` forwarding to an older peer without it rejects
                // out-of-order pipelined chunks; retry once sequentially on one reused connection.
                continue
            } catch let failure as AgentPaneFilePutFailure {
                throw failure
            } catch {
                throw AgentPaneFilePutFailure(error)
            }
        }
        throw AgentPaneFilePutFailure.failed
    }

    private nonisolated static func streamOnce(
        sessionId: String, name: String, size: Int, source: FilePutSource, transport: any AcpmuxRPCTransport,
        chunkBytes: Int = filePutChunkBytes, limit: Int = 1 << 20, forceWindow: Int? = nil,
        cancel: (@Sendable (_ uploadId: String) async -> Void)? = nil) async throws -> String {
        let handle: FileHandle?
        switch source {
        case .data: handle = nil
        case .file(let url): handle = try FileHandle(forReadingFrom: url)
        }
        defer { try? handle?.close() }

        var upload: String?
        do {
            try await transport.start()
            var buffer = Data()

            let initReq: [String: Any] = [
                "jsonrpc": "2.0", "id": 1, "method": "initialize",
                "params": ["protocolVersion": 1, "clientInfo": ["name": "cmux-next-agent-pane", "version": "1"], "clientCapabilities": [:]],
            ]
            try await transport.send(try encodeRPCLine(initReq))
            let hello = try await waitForRPCReply(id: 1, buffer: &buffer, transport: transport, limit: limit)
            let meta = (hello["_meta"] as? [String: Any])?["acpmux"] as? [String: Any]
            let features = meta?["features"] as? [String] ?? []
            guard features.contains(filePutChunksFeature) else {
                throw Failure.unsupportedFeature(filePutChunksFeature)
            }
            let window = max(1, forceWindow ?? (features.contains(filePutWindowFeature) ? filePutWindowChunks : 1))

            try Task.checkCancellation()
            try await transport.send(try encodeRPCLine([
                "jsonrpc": "2.0", "id": 2, "method": filePutBeginMethod,
                "params": ["sessionId": sessionId, "fileName": name, "size": size],
            ]))
            let started = try await waitForRPCReply(id: 2, buffer: &buffer, transport: transport, limit: limit)
            guard let uploadId = started["uploadId"] as? String, !uploadId.isEmpty else {
                throw AgentPaneFilePutFailure.failed
            }
            upload = uploadId

            var nextId = 3
            var offset = 0
            var pendingChunks: [Int: Int] = [:]
            var finishId: Int?

            while true {  // wakeup-allow: awaits pipelined chunk/finish replies until finish answers, EOF, error or deadline
                if buffer.firstIndex(of: 0x0A) == nil {
                    while pendingChunks.count < window && offset < size {
                        try Task.checkCancellation()
                        let maxBytes = min(chunkBytes, size - offset)
                        let piece: Data
                        switch source {
                        case .data(let data):
                            let start = data.index(data.startIndex, offsetBy: offset)
                            piece = Data(data[start..<data.index(start, offsetBy: maxBytes)])
                        case .file:
                            guard let read = try handle?.read(upToCount: maxBytes), !read.isEmpty else {
                                throw AgentPaneFilePutFailure.failed
                            }
                            piece = read
                        }
                        guard !piece.isEmpty else { throw AgentPaneFilePutFailure.failed }
                        let end = offset + piece.count
                        let id = nextId
                        nextId += 1
                        try await transport.send(try encodeRPCLine([
                            "jsonrpc": "2.0", "id": id, "method": filePutChunkMethod,
                            "params": [
                                "sessionId": sessionId, "uploadId": uploadId,
                                "offset": offset, "data": piece.base64EncodedString(),
                            ],
                        ]))
                        pendingChunks[id] = end
                        offset = end
                    }
                    if offset == size && finishId == nil && (window > 1 || pendingChunks.isEmpty) {
                        try Task.checkCancellation()
                        let id = nextId
                        nextId += 1
                        var params: [String: Any] = [
                            "sessionId": sessionId, "uploadId": uploadId, "fileName": name, "size": size,
                        ]
                        if window > 1 && !pendingChunks.isEmpty { params["chunksInFlight"] = true }
                        try await transport.send(try encodeRPCLine([
                            "jsonrpc": "2.0", "id": id, "method": filePutFinishMethod, "params": params,
                        ]))
                        finishId = id
                    }
                }

                let frame = try await nextRPCLine(buffer: &buffer, transport: transport, limit: limit)
                guard let object = try? JSONSerialization.jsonObject(with: frame) as? [String: Any],
                      let id = (object["id"] as? NSNumber)?.intValue,
                      pendingChunks[id] != nil || id == finishId else { continue }
                if let error = object["error"] as? [String: Any] {
                    throw AcpmuxRPCError(error)
                }
                let result = object["result"] as? [String: Any] ?? [:]
                if let expectedEnd = pendingChunks.removeValue(forKey: id) {
                    guard let next = result["offset"] as? NSNumber, next.intValue == expectedEnd else {
                        throw AgentPaneFilePutFailure.failed
                    }
                } else if id == finishId {
                    guard let path = result["path"] as? String, !path.isEmpty else {
                        throw AgentPaneFilePutFailure.failed
                    }
                    return path
                }
            }
        } catch {
            if let upload, let cancel { await cancel(upload) }
            throw error
        }
    }

    private nonisolated static func encodeRPCLine(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object) + Data([0x0A])
    }

    private nonisolated static func nextRPCLine(
        buffer: inout Data, transport: any AcpmuxRPCTransport, limit: Int) async throws -> Data {
        while true {  // wakeup-allow: awaits socket bytes until a full JSON-RPC line, EOF, error or deadline
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<newline]
                guard line.count <= limit else { throw Failure.rpc("acpmux file_put reply too large") }
                let frame = Data(line)
                buffer.removeSubrange(buffer.startIndex...newline)
                return frame
            }
            if buffer.count > limit { throw Failure.rpc("acpmux file_put reply too large") }
            guard let chunk = try await transport.receive() else { throw Failure.closed }
            buffer += chunk
        }
    }

    private nonisolated static func waitForRPCReply(
        id: Int, buffer: inout Data, transport: any AcpmuxRPCTransport, limit: Int) async throws -> [String: Any] {
        while true {  // wakeup-allow: awaits matching JSON-RPC reply line on socket
            let frame = try await nextRPCLine(buffer: &buffer, transport: transport, limit: limit)
            if let parsed = try detailedReply(to: id, in: frame) { return parsed }
        }
    }

    /// Drops staged upload `upload` on the peer (`_acpmux/file_put_cancel`), from a fresh task: the
    /// put's own task may be the one that was cancelled (the page's x), and a call made from it is
    /// torn down before it is sent, which would leave the upload staged on the peer.
    private static func cancelStaged(_ upload: String, sessionId: String,
                                     send: @escaping @Sendable (_ method: String, _ params: [String: any Sendable]) async throws -> [String: Any]) async {
        // task-owner: one cleanup call, bounded by the call's own deadline and awaited right here;
        // unstructured so it does not inherit the put's cancellation.
        await Task {
            _ = try? await send(filePutCancelMethod, ["sessionId": sessionId, "uploadId": upload])
        }.value
    }
}
