import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A file dropped into a chat on an ssh peer goes through this Mac's acpmux to the peer
/// (`_acpmux/file_put`): only to an acpmux that says it takes files, and an older one here or on
/// the peer reads as "this chat takes no uploads".
struct AgentPaneFilePutTests {
    @Test func aFileIsSentOnlyAfterTheDaemonSaysItTakesFilesAndAnswersItsPathThere() async throws {
        let stream = Stream(chunks: [
            (1, Self.line(["id": 1, "result": ["_meta": ["acpmux": ["features": ["trustGate", "filePut"]]]]])),
            (2, Self.line(["id": 2, "result": ["path": "/home/me/.acpmux/uploads/s/1/state.sqlite", "peer": "huge-blue"]])),
        ])
        let path = try await AcpmuxStatusClient.putFile(sessionId: "s", name: "state.sqlite", data: Data([0, 1, 0xff])) { params in
            try await AcpmuxStatusClient.exchange(AcpmuxStatusClient.filePutMethod, params: params, transport: stream,
                                                  detailed: true, requiredFeature: AcpmuxStatusClient.filePutFeature)
        }
        #expect(path == "/home/me/.acpmux/uploads/s/1/state.sqlite")
        let sent = try Self.requests(await stream.writes())
        #expect(sent.map { $0["method"] as? String } == ["initialize", "_acpmux/file_put"])
        let params = try #require(sent.last?["params"] as? [String: String])
        #expect(params == ["sessionId": "s", "fileName": "state.sqlite", "data": Data([0, 1, 0xff]).base64EncodedString()])
    }

    @Test func anOlderAcpmuxHereOrOnThePeerTakesNoFiles() async throws {
        // This Mac's acpmux predates the method: the bytes never go.
        let older = Stream(chunks: [(1, Self.line(["id": 1, "result": ["_meta": ["acpmux": ["features": ["trustGate"]]]]]))])
        await #expect(throws: AgentPaneFilePutFailure.unsupported) {
            try await AcpmuxStatusClient.putFile(sessionId: "s", name: "a.txt", data: Data("x".utf8)) { params in
                try await AcpmuxStatusClient.exchange(AcpmuxStatusClient.filePutMethod, params: params, transport: older,
                                                      detailed: true, requiredFeature: AcpmuxStatusClient.filePutFeature)
            }
        }
        #expect(try Self.requests(await older.writes()).map { $0["method"] as? String } == ["initialize"])
        // This Mac's takes files, the peer's does not.
        let peer = Stream(chunks: [
            (1, Self.line(["id": 1, "result": ["_meta": ["acpmux": ["features": ["filePut"]]]]])),
            (2, Self.line(["id": 2, "error": ["code": -32601, "message": "Method not found: _acpmux/file_put",
                                              "data": ["reason": "filePut.unsupported"]]])),
        ])
        await #expect(throws: AgentPaneFilePutFailure.unsupported) {
            try await AcpmuxStatusClient.putFile(sessionId: "s", name: "a.txt", data: Data("x".utf8)) { params in
                try await AcpmuxStatusClient.exchange(AcpmuxStatusClient.filePutMethod, params: params, transport: peer,
                                                      detailed: true, requiredFeature: AcpmuxStatusClient.filePutFeature)
            }
        }
    }

    @Test func refusalsMapToWhatTheComposerSays() {
        #expect(AgentPaneFilePutFailure(AcpmuxRPCError(code: -32601, message: "Method not found")) == .unsupported)
        #expect(AgentPaneFilePutFailure(AcpmuxRPCError(code: -32602, name: "filePut.tooLarge", message: "big")) == .tooLarge)
        #expect(AgentPaneFilePutFailure(AcpmuxRPCError(code: -32602, name: "filePut.name", message: "name")) == .failed)
        #expect(AgentPaneFilePutFailure(AcpmuxStatusClient.Failure.unsupportedFeature("filePut")) == .unsupported)
        #expect(AgentPaneFilePutFailure(AcpmuxStatusClient.Failure.unreachable("no daemon")) == .failed)
    }

    @Test func resumableUploadUsesBoundedChunksAndCommitsThePath() async throws {
        let data = Data(repeating: 7, count: AcpmuxStatusClient.filePutChunkBytes * 2 + 3)
        let calls = CallLog()
        let path = try await AcpmuxStatusClient.putFileChunked(sessionId: "s", name: "big.bin", data: data) { method, params in
            await calls.add(method)
            switch method {
            case AcpmuxStatusClient.filePutBeginMethod: return ["uploadId": "0190a000-0000-7000-8000-000000000000"]
            case AcpmuxStatusClient.filePutChunkMethod:
                let offset = params["offset"] as? Int ?? 0
                let bytes = Data(base64Encoded: params["data"] as? String ?? "")?.count ?? 0
                return ["offset": offset + bytes]
            default: return ["path": "/uploads/s/big.bin"]
            }
        }
        #expect(path == "/uploads/s/big.bin")
        let methods = await calls.methods()
        #expect(methods == ["_acpmux/file_put_begin", "_acpmux/file_put_chunk", "_acpmux/file_put_chunk", "_acpmux/file_put_chunk", "_acpmux/file_put_finish"])
    }

    /// A file past the former 1 GiB peer limit starts its chunked put: the begin declares its whole
    /// size. The bytes are declared (`Data(count:)`, zero pages never touched); the begin's answer
    /// names no upload, so the put stops there, before any chunk is read.
    @Test func aChunkedPutOfAnySizeBegins() async throws {
        let size = (1 << 30) + 1
        let calls = CallLog()
        await #expect(throws: AgentPaneFilePutFailure.failed) {
            try await AcpmuxStatusClient.putFileChunked(sessionId: "s", name: "recording.mov", data: Data(count: size)) { method, params in
                await calls.add("\(method) \(params["size"] as? Int ?? -1)")
                return [:]
            }
        }
        #expect(await calls.methods() == ["_acpmux/file_put_begin \(size)"])
    }

    /// A cancelled RPC refuses to send: cleanup must use a fresh task, or the peer retains its
    /// stage. Exercise both a chunk and finish in flight without a polling loop or fixed wait.
    @Test(.timeLimit(.minutes(1)), arguments: [AcpmuxStatusClient.filePutChunkMethod, AcpmuxStatusClient.filePutFinishMethod])
    func cancellingAnInFlightPutCleansThePeerFromAnUncancelledTask(blockedMethod: String) async throws {
        let peer = CancellablePeer(blockedMethod: blockedMethod)
        let put = Task {
            try await AcpmuxStatusClient.putFileChunked(sessionId: "s", name: "large.bin",
                                                       data: Data(repeating: 7, count: AcpmuxStatusClient.filePutChunkBytes + 3)) { method, params in
                let reply = try await peer.send(method, params: params)
                return reply.mapValues { $0 as Any }
            }
        }
        await peer.waitUntilBlocked()
        put.cancel()
        let result = await put.result
        #expect((try? result.get()) == nil, "a cancelled transfer must not publish a path")
        let (stageRemains, cancellations) = await peer.snapshot()
        #expect(!stageRemains, "the peer's staged file is removed before the put returns")
        #expect(cancellations == [false], "one cleanup call runs outside the cancelled upload task")
    }

    /// Review of #27012 (P2): a chunked put cancelled while its finish was pending (the page's x on
    /// a dictation upload to a peer) sent its `file_put_cancel` from the cancelled task, whose call
    /// is torn down at once, so the peer kept the upload it staged. The cleanup now runs in a fresh
    /// task that is not cancelled.
    @Test func aPutCancelledDuringItsFinishCleansUpFromATaskThatIsNotCancelled() async throws {
        let data = Data(repeating: 7, count: AcpmuxStatusClient.filePutChunkBytes + 3)
        let calls = CallLog()
        let put = Task {
            try await AcpmuxStatusClient.putFileChunked(sessionId: "s", name: "big.bin", data: data) { method, params in
                await calls.add(method, cancelled: Task.isCancelled)
                switch method {
                case AcpmuxStatusClient.filePutBeginMethod: return ["uploadId": "0190a000-0000-7000-8000-000000000000"]
                case AcpmuxStatusClient.filePutChunkMethod:
                    let offset = params["offset"] as? Int ?? 0
                    let bytes = Data(base64Encoded: params["data"] as? String ?? "")?.count ?? 0
                    return ["offset": offset + bytes]
                case AcpmuxStatusClient.filePutFinishMethod:
                    // The peer's transfer is in flight until the call is torn down.
                    try await Task.sleep(for: .seconds(600))
                    return ["path": "/uploads/s/big.bin"]
                default: return [:]
                }
            }
        }
        for _ in 0..<300 {
            if await calls.methods().contains(AcpmuxStatusClient.filePutFinishMethod) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        put.cancel()
        let result = await put.result
        #expect((try? result.get()) == nil, "a cancelled put answers no path")
        let entries = await calls.entries
        let cancels = entries.filter { $0.method == AcpmuxStatusClient.filePutCancelMethod }
        #expect(cancels.count == 1, "the staged upload is cancelled on the peer")
        #expect(cancels.allSatisfy { !$0.cancelled }, "the cleanup ran in a task that was not cancelled")
    }

    @Test func aHostWithoutAnAcpmuxTakesNoFiles() async {
        await #expect(throws: AgentPaneFilePutFailure.unsupported) {
            try await MockAgentPaneHost().putFile(sessionId: "s", name: "a.txt", data: Data("x".utf8))
        }
    }

    private static func requests(_ payloads: [Data]) throws -> [[String: Any]] {
        try payloads.flatMap { payload in
            try payload.split(separator: 0x0A).map { try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] ?? [:] }
        }
    }

    private static func line(_ object: [String: Any]) -> Data {
        // Fixtures contain only Foundation JSON values.
        (try? JSONSerialization.data(withJSONObject: object)).map { $0 + Data([0x0A]) } ?? Data()
    }

    private actor Stream: AcpmuxRPCTransport {
        private var chunks: [(writes: Int, data: Data)]
        private var sent: [Data] = []
        init(chunks: [(Int, Data)]) { self.chunks = chunks }
        func start() async throws {}
        func send(_ data: Data) async throws { sent.append(data) }
        func receive() async throws -> Data? {
            guard !chunks.isEmpty else { return nil }
            let next = chunks.removeFirst()
            #expect(sent.count == next.writes, "the file went before the feature handshake")
            return next.data
        }
        func writes() -> [Data] { sent }
    }

    private actor CancellablePeer {
        let blockedMethod: String
        private var stageRemains = false
        private var cancellations: [Bool] = []
        private var blocked = false
        private var entered: CheckedContinuation<Void, Never>?

        init(blockedMethod: String) { self.blockedMethod = blockedMethod }

        func waitUntilBlocked() async {
            if blocked { return }
            await withCheckedContinuation { entered = $0 }
        }

        func snapshot() -> (Bool, [Bool]) { (stageRemains, cancellations) }

        func send(_ method: String, params: [String: any Sendable]) async throws -> [String: any Sendable] {
            if method == AcpmuxStatusClient.filePutCancelMethod {
                cancellations.append(Task.isCancelled)
                // Acpmux's exchange checks cancellation before sending the cleanup request.
                try Task.checkCancellation()
                stageRemains = false
                return [:]
            }
            try Task.checkCancellation()
            if method == AcpmuxStatusClient.filePutBeginMethod {
                stageRemains = true
                return ["uploadId": "0190a000-0000-7000-8000-000000000000"]
            }
            if method == blockedMethod {
                blocked = true
                entered?.resume()
                entered = nil
                // A pending RPC stays blocked until its caller cancels; its sole timeout is
                // cancelled with that task. The test's time limit bounds a broken fixture too.
                try await Task.sleep(for: .seconds(600))
            }
            if method == AcpmuxStatusClient.filePutChunkMethod {
                let offset = params["offset"] as? Int ?? 0
                let count = Data(base64Encoded: params["data"] as? String ?? "")?.count ?? 0
                return ["offset": offset + count]
            }
            return ["path": "/uploads/s/large.bin"]
        }
    }

    @Test func streamedPutPipelinesWindowChunksAndMarksFinishInFlight() async throws {
        let payload = Data((0..<48).map { UInt8($0 % 251) })
        let peer = WindowedTransport(features: ["filePutChunks", "filePutWindow"])
        let path = try await AcpmuxStatusClient.putFileStreamed(
            sessionId: "s", name: "archive.dmg", data: payload, transport: peer, chunkBytes: 4
        )
        #expect(path == "/uploads/s/archive.dmg")
        let snapshot = await peer.snapshot()
        #expect(snapshot.initCount == 1, "one initialize handshake serves the entire upload")
        #expect(snapshot.maxInFlightChunks == AcpmuxStatusClient.filePutWindowChunks,
                "windowed sender keeps 8 chunks in flight instead of stop-and-wait")
        #expect(snapshot.finishHadChunksInFlight, "finish goes behind the last chunk with chunksInFlight: true")
        #expect(snapshot.assembled == payload)
    }

    @Test func streamedPutFallsBackToSequentialOnDaemonWithoutWindowFeature() async throws {
        let payload = Data((0..<16).map { UInt8($0 + 1) })
        let peer = WindowedTransport(features: ["filePutChunks"])
        let path = try await AcpmuxStatusClient.putFileStreamed(
            sessionId: "s", name: "older.bin", data: payload, transport: peer, chunkBytes: 4
        )
        #expect(path == "/uploads/s/older.bin")
        let snapshot = await peer.snapshot()
        #expect(snapshot.initCount == 1, "even without filePutWindow, the single connection avoids per-chunk handshakes")
        #expect(snapshot.maxInFlightChunks == 1, "older daemon receives one chunk per round trip")
        #expect(!snapshot.finishHadChunksInFlight, "older daemon receives finish without chunksInFlight")
        #expect(snapshot.assembled == payload)
    }

    @Test func streamedPutRefusesDaemonWithoutFilePutChunksFeature() async {
        let peer = WindowedTransport(features: ["filePut"])
        await #expect(throws: AgentPaneFilePutFailure.unsupported) {
            try await AcpmuxStatusClient.putFileStreamed(
                sessionId: "s", name: "a.dmg", data: Data(repeating: 1, count: 8), transport: peer, chunkBytes: 4
            )
        }
        let snapshot = await peer.snapshot()
        #expect(snapshot.initCount == 1)
        #expect(snapshot.begins == 0, "no begin is sent when filePutChunks is absent")
    }

    @Test func streamedPutCancelsUploadOnChunkError() async {
        let peer = WindowedTransport(features: ["filePutChunks", "filePutWindow"], failChunkAtOffset: 4)
        let cancels = CallLog()
        await #expect(throws: AgentPaneFilePutFailure.failed) {
            try await AcpmuxStatusClient.putFileStreamed(
                sessionId: "s", name: "broken.dmg", data: Data(repeating: 9, count: 16),
                transport: peer, chunkBytes: 4,
                cancel: { uploadId in await cancels.add(uploadId) }
            )
        }
        #expect(await cancels.methods() == ["up-window-1"])
    }

    private actor WindowedTransport: AcpmuxRPCTransport {
        struct Snapshot: Sendable {
            let initCount: Int
            let begins: Int
            let maxInFlightChunks: Int
            let finishHadChunksInFlight: Bool
            let assembled: Data
        }

        private let features: [String]
        private let failChunkAtOffset: Int?
        private var initCount = 0
        private var begins = 0
        private var maxInFlightChunks = 0
        private var finishHadChunksInFlight = false
        private var pendingChunks: [(id: Int, offset: Int, bytes: Data)] = []
        private var writtenByOffset: [Int: Data] = [:]
        private var finishRequest: (id: Int, name: String)?
        private var readyReplies: [Data] = []

        init(features: [String], failChunkAtOffset: Int? = nil) {
            self.features = features
            self.failChunkAtOffset = failChunkAtOffset
        }

        private func encode(_ object: [String: Any]) -> Data {
            (try? JSONSerialization.data(withJSONObject: object)).map { $0 + Data([0x0A]) } ?? Data()
        }

        func start() async throws {}

        func send(_ data: Data) async throws {
            for raw in data.split(separator: 0x0A) {
                guard let req = try JSONSerialization.jsonObject(with: Data(raw)) as? [String: Any],
                      let id = (req["id"] as? NSNumber)?.intValue,
                      let method = req["method"] as? String else { continue }
                let params = req["params"] as? [String: Any] ?? [:]
                switch method {
                case "initialize":
                    initCount += 1
                    readyReplies.append(encode([
                        "id": id, "result": ["_meta": ["acpmux": ["features": features]]],
                    ]))
                case AcpmuxStatusClient.filePutBeginMethod:
                    begins += 1
                    readyReplies.append(encode([
                        "id": id, "result": ["uploadId": "up-window-1"],
                    ]))
                case AcpmuxStatusClient.filePutChunkMethod:
                    let offset = (params["offset"] as? NSNumber)?.intValue ?? 0
                    let bytes = Data(base64Encoded: params["data"] as? String ?? "") ?? Data()
                    pendingChunks.append((id: id, offset: offset, bytes: bytes))
                    if pendingChunks.count > maxInFlightChunks { maxInFlightChunks = pendingChunks.count }
                case AcpmuxStatusClient.filePutFinishMethod:
                    finishHadChunksInFlight = (params["chunksInFlight"] as? Bool) == true
                    finishRequest = (id: id, name: params["fileName"] as? String ?? "file")
                default:
                    break
                }
            }
        }

        func receive() async throws -> Data? {
            if !readyReplies.isEmpty { return readyReplies.removeFirst() }
            // Answer chunks out of order (newest first) when windowed, proving id-based matching.
            if !pendingChunks.isEmpty {
                let chunk = pendingChunks.count > 1 ? pendingChunks.removeLast() : pendingChunks.removeFirst()
                if failChunkAtOffset == chunk.offset {
                    return encode([
                        "id": chunk.id, "error": ["code": -32000, "message": "disk full"],
                    ])
                }
                writtenByOffset[chunk.offset] = chunk.bytes
                return encode([
                    "id": chunk.id, "result": ["offset": chunk.offset + chunk.bytes.count],
                ])
            }
            if let finish = finishRequest {
                finishRequest = nil
                return encode([
                    "id": finish.id, "result": ["path": "/uploads/s/\(finish.name)"],
                ])
            }
            return nil
        }

        func snapshot() -> Snapshot {
            var assembled = Data()
            for offset in writtenByOffset.keys.sorted() {
                if let piece = writtenByOffset[offset] { assembled += piece }
            }
            return Snapshot(
                initCount: initCount, begins: begins, maxInFlightChunks: maxInFlightChunks,
                finishHadChunksInFlight: finishHadChunksInFlight, assembled: assembled
            )
        }
    }

    private actor CallLog {
        var entries: [(method: String, cancelled: Bool)] = []
        func add(_ method: String, cancelled: Bool = false) { entries.append((method, cancelled)) }
        func methods() -> [String] { entries.map(\.method) }
    }
}
