import Foundation
import os
import Testing
@testable import CmuxNextDaemon

/// Remote/carrier terminal attachments cross `cmux-remote`'s line-oriented `MuxControl` bridge, so:
/// 1. Only a direct local Unix endpoint advertises `attach-frames-v1` (remote endpoints omit it so
///    the VM daemon never writes newline-less binary frames that stall `read_until(b'\n')`).
/// 2. Typing sends `cmd: "send"` with `no_reply: true` via `LineTransport.sendOneWay`, engaging
///    `cmux-remote`'s compact binary `CMXI` path without leaking a waiter when the ack is suppressed.
@Suite(.timeLimit(.minutes(1))) struct TerminalAttachRemoteWireTests {
    @Test func remoteEndpointOmitsAttachFramesAndLocalEndpointIncludesIt() async throws {
        let daemon = try RemoteAttachStubDaemon()
        defer { daemon.stop() }

        let remote = try await TerminalAttachment.attach(
            endpoint: DaemonEndpoint(socketPath: daemon.path, isRemote: true),
            target: .init(surface: SurfaceID(rawValue: 7)),
            size: CellSize(cols: 80, rows: 24), claimGeometry: false)
        defer { remote.detachNow() }
        let remoteCaps = try await daemon.waitForCapabilities(count: 1)[0]
        #expect(!remoteCaps.contains(AttachOutputFrame.capability))

        let local = try await TerminalAttachment.attach(
            endpoint: DaemonEndpoint(socketPath: daemon.path),
            target: .init(surface: SurfaceID(rawValue: 7)),
            size: CellSize(cols: 80, rows: 24), claimGeometry: false)
        defer { local.detachNow() }
        let localCaps = try await daemon.waitForCapabilities(count: 2)[1]
        #expect(localCaps.contains(AttachOutputFrame.capability))
    }

    @Test func enqueueInputSendsNoReplyOneWayWithoutLeakingWaiters() async throws {
        let daemon = try RemoteAttachStubDaemon()
        defer { daemon.stop() }

        let attachment = try await TerminalAttachment.attach(
            endpoint: DaemonEndpoint(socketPath: daemon.path, isRemote: true),
            target: .init(surface: SurfaceID(rawValue: 7)),
            size: CellSize(cols: 80, rows: 24), claimGeometry: false)
        defer { attachment.detachNow() }

        attachment.enqueueInput(Data("abc".utf8))
        let sends = try await daemon.waitForSends(count: 1)
        #expect(sends == [.init(surface: 7, bytes: "YWJj", noReply: true)])

        // Direct check on LineTransport: `sendOneWay` writes without registering a pending waiter.
        let transport = try LineTransport(path: daemon.path)
        defer { transport.close() }
        transport.start(onEvent: { _, _, _ in }, onClose: { _ in })
        try transport.sendOneWay { id in
            try WireCoding.encodeRequest(SendInputRequest(surface: SurfaceID(rawValue: 7), bytes: Data("z".utf8), noReply: true), id: id)
        }
        #expect(transport.pendingWaiterCount == 0)
        let after = try await daemon.waitForSends(count: 2)
        #expect(after[1] == .init(surface: 7, bytes: "eg==", noReply: true))
    }
}

private struct RecordedSend: Equatable, Sendable {
    var surface: Int
    var bytes: String
    var noReply: Bool
}

private nonisolated final class RemoteAttachStubDaemon: @unchecked Sendable {
    let path: String
    private let descriptor: Int32
    private let caps = OSAllocatedUnfairLock<[[String]]>(initialState: [])
    private let sends = OSAllocatedUnfairLock<[RecordedSend]>(initialState: [])

    init() throws {
        path = FileManager.default.temporaryDirectory.appendingPathComponent("rem-\(UUID().uuidString.prefix(8)).sock").path
        descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let path = path
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: path.utf8)
            buffer[path.utf8.count] = 0
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(descriptor, 8) == 0 else { throw POSIXError(.EADDRINUSE) }
        Thread.detachNewThread { [self] in
            while true {
                let client = accept(descriptor, nil, nil)
                guard client >= 0 else { return }
                Thread.detachNewThread { self.serve(client) }
            }
        }
    }

    func waitForCapabilities(count: Int) async throws -> [[String]] {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            let now = caps.withLock { $0 }
            if now.count >= count { return now }
            try await Task.sleep(for: .milliseconds(10))
        }
        return caps.withLock { $0 }
    }

    func waitForSends(count: Int) async throws -> [RecordedSend] {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            let now = sends.withLock { $0 }
            if now.count >= count { return now }
            try await Task.sleep(for: .milliseconds(10))
        }
        return sends.withLock { $0 }
    }

    private func serve(_ client: Int32) {
        defer { close(client) }
        let reply = { (object: [String: Any]) in
            guard var line = try? JSONSerialization.data(withJSONObject: object) else { return }
            line.append(0x0A)
            _ = line.withUnsafeBytes { send(client, $0.baseAddress, line.count, 0) }
        }
        let identity: [String: Any] = ["app": "cmux-tui", "protocol": 12, "generation": "boot-1", "capabilities": ["attach-frames-v1"]]
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = recv(client, &chunk, chunk.count, 0)
            guard count > 0 else { return }
            buffer += Data(chunk[0..<count])
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                let cmd = object["cmd"] as? String ?? ""
                if cmd == "set-client-info", let list = object["capabilities"] as? [String] {
                    caps.withLock { $0.append(list) }
                }
                if cmd == "send" {
                    let surface = object["surface"] as? Int ?? -1
                    let bytes = object["bytes"] as? String ?? ""
                    let noReply = object["no_reply"] as? Bool ?? false
                    sends.withLock { $0.append(.init(surface: surface, bytes: bytes, noReply: noReply)) }
                    if noReply { continue }
                }
                guard let id = object["id"] else { continue }
                let data: [String: Any] = switch cmd {
                case "identify": identity
                case "attach-surface": ["lease": "l1"]
                default: [:]
                }
                reply(["id": id, "ok": true, "data": data])
            }
        }
    }

    func stop() {
        close(descriptor)
        unlink(path)
    }
}
