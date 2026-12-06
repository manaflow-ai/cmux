import CmuxNextCompat
import Foundation
import Network

extension AcpmuxHeldLine {
    /// What a line's `initialize` reply advertised and the bytes read past it.
    nonisolated struct Hello: Sendable {
        let features: [String]
        let capabilities: [String]
        let leftover: Data
    }

    /// Starts `connection` and sends `initialize`: what its reply advertised and the bytes past it.
    nonisolated static func handshake(_ connection: NWConnection) async throws -> Hello {
        try await AcpmuxStatusClient.start(connection)
        let hello: [String: Any] = [
            "jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": ["protocolVersion": 1, "clientInfo": ["name": "cmux-next-agent-pane", "version": "1"],
                       "clientCapabilities": [:]] as [String: Any],
        ]
        try await AcpmuxStatusClient.send(try JSONSerialization.data(withJSONObject: hello) + Data([0x0A]), on: connection)
        var buffer = Data()
        while true {  // wakeup-allow: each pass awaits socket data; EOF, error or `drop` (connection cancel) ends it
            guard let chunk = try await AcpmuxStatusClient.receive(on: connection) else { throw AcpmuxStatusClient.Failure.closed }
            buffer += chunk
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer.removeSubrange(buffer.startIndex...newline)
                guard let result = try AcpmuxStatusClient.detailedReply(to: 1, in: line) else { continue }
                let meta = (result["_meta"] as? [String: Any])?["acpmux"] as? [String: Any]
                return Hello(features: meta?["features"] as? [String] ?? [],
                             capabilities: meta?["capabilities"] as? [String] ?? [], leftover: Data(buffer))
            }
            if buffer.count > AcpmuxCheckedLine.maxLine { throw AcpmuxStatusClient.Failure.rpc("initialize reply too large") }
        }
    }
}
