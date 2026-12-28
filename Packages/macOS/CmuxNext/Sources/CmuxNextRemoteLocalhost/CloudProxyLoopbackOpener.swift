import CmuxEgress
import CmuxNextCompat
import CryptoKit
import Foundation
import Network

/// Opens a machine loopback tunnel through an authenticated local HTTP proxy.
///
/// `cmux-cloud` returns one random credential with each browser route.
/// Chromium never receives that credential: the app's peer-checked proxy calls
/// this opener, which mutually authenticates a `CONNECT` request with HMAC.
public struct CloudProxyLoopbackOpener: LoopbackTunnelOpening {
    private static let maxResponseHeadBytes = 16 * 1024
    private let proxyPort: UInt16
    private let credential: ProxyCredential
    private let handshakeTimeout: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    // concurrency-allow: Network.framework requires an event-delivery queue; it protects no mutable Swift state.
    private let queue: DispatchQueue

    /// Creates an opener for one authenticated `cmux-cloud` browser route.
    ///
    /// - Parameters:
    ///   - proxyPort: The local proxy port returned by `cloud.browser.open`.
    ///   - credential: The per-route HMAC credential returned by `cloud.browser.open`.
    ///   - handshakeTimeout: The maximum time to wait for the proxy's CONNECT response. The proxy answers once the
    ///     machine's port is open, and a paused machine wakes first (12 s measured), so this is not a local handshake.
    public init(
        proxyPort: UInt16,
        credential: ProxyCredential,
        handshakeTimeout: Duration = .seconds(60)
    ) {
        self.init(
            proxyPort: proxyPort,
            credential: credential,
            handshakeTimeout: handshakeTimeout,
            sleep: { duration in
                // wakeup-allow: one bounded, cancellable network-handshake deadline; tests inject this clock.
                try await ContinuousClock().sleep(for: duration)
            }
        )
    }

    /// Test seam for advancing the one-shot handshake deadline without wall-clock delay.
    init(
        proxyPort: UInt16,
        credential: ProxyCredential,
        handshakeTimeout: Duration,
        sleep: @escaping @Sendable (Duration) async throws -> Void
    ) {
        self.proxyPort = proxyPort
        self.credential = credential
        self.handshakeTimeout = handshakeTimeout
        self.sleep = sleep
        queue = DispatchQueue(label: "com.cmuxterm.next.cloud-browser-proxy", qos: .userInitiated)
    }

    public func openTunnel(host: String, port: UInt16) async throws(LoopbackTunnelFailure) -> any LoopbackTunnel {
        guard let endpointPort = NWEndpoint.Port(rawValue: proxyPort) else {
            throw .linkDown
        }
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 15
        tcp.noDelay = true
        let connection = CmuxEgress.connection(host: .ipv4(.loopback), port: endpointPort, using: NWParameters(tls: nil, tcp: tcp), site: "CmuxNextRemoteLocalhost.CloudProxyLoopbackOpener")
        do {
            return try await withTaskCancellationHandler {
                guard await connection.ready(on: queue) else {
                    // Nothing listens on the proxy's port: the bridge's proxy process ended. The machine may be fine.
                    throw LoopbackTunnelFailure.linkDown
                }
                let bracketed: Bool = host.contains(":") && !host.hasPrefix("[")
                let authority: String = bracketed ? "[\(host)]:\(port)" : "\(host):\(port)"
                let nonce = ProxyCredential.randomToken(bytes: 32)
                let clientProof = Self.authenticationCode(
                    secret: credential.password,
                    message: "cmux-client-v1\n\(nonce)\n\(authority)"
                )
                var requestText: String = "CONNECT \(authority) HTTP/1.1\r\n"
                requestText += "Host: \(authority)\r\n"
                requestText += "Proxy-Authorization: CMUX \(credential.username):\(nonce):\(clientProof)\r\n"
                requestText += "Connection: close\r\n\r\n"
                let request = Data(requestText.utf8)
                try await connection.sendAll(request)
                let (head, rest) = try await handshakeResponse(from: connection)
                if let failure = Self.refusal(head) {
                    connection.cancel()
                    throw failure
                }
                guard Self.isEstablished(head), Self.hasValidServerProof(
                    head,
                    secret: credential.password,
                    message: "cmux-server-v1\n\(nonce)\n\(authority)"
                ) else {
                    connection.cancel()
                    throw LoopbackTunnelFailure.other("Cloud browser proxy refused the tunnel")
                }
                return CloudProxyLoopbackTunnel(connection: connection, initialData: rest)
            } onCancel: {
                connection.cancel()
            }
        } catch let failure as LoopbackTunnelFailure {
            connection.cancel()
            throw failure
        } catch {
            connection.cancel()
            throw .other("Cloud browser proxy connection failed")
        }
    }

    private func handshakeResponse(from connection: NWConnection) async throws(LoopbackTunnelFailure) -> (Data, Data) {
        do {
            // concurrency-allow: the injected sleeper honors cancellation and timeout cancels NWConnection, so both group children exit.
            return try await withThrowingTaskGroup(of: (Data, Data).self) { group in
                group.addTask { try await Self.readResponseHead(from: connection) }
                group.addTask {
                    // wakeup-allow: this is the handshake's one-shot deadline, not polling or settling.
                    try await sleep(handshakeTimeout)
                    connection.cancel()
                    throw LoopbackTunnelFailure.unavailable("Cloud browser proxy did not answer in time")
                }
                defer { group.cancelAll() }
                guard let response = try await group.next() else {
                    throw LoopbackTunnelFailure.other("Cloud browser proxy connection ended")
                }
                return response
            }
        } catch let failure as LoopbackTunnelFailure {
            throw failure
        } catch {
            throw .other("Cloud browser proxy connection failed")
        }
    }

    private static func readResponseHead(from connection: NWConnection) async throws -> (Data, Data) {
        var buffer = Data()
        while buffer.count <= maxResponseHeadBytes {
            let (chunk, complete) = try await connection.receiveChunk(max: 4096)
            if let chunk { buffer.append(chunk) }
            if buffer.count > maxResponseHeadBytes {
                throw LoopbackTunnelFailure.other("Cloud browser proxy returned an oversized response")
            }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8))?.upperBound {
                return (Data(buffer[..<end]), Data(buffer[end...]))
            }
            if complete { break }
        }
        throw LoopbackTunnelFailure.other("Cloud browser proxy returned an invalid response")
    }

    /// Why the proxy says the tunnel did not open, from its `X-Cmux-Reason` on a `502` (cloud-ts
    /// apps/cmux-bridge/src/browser.ts): `refused` is a port nothing listens on, `unreachable` a machine or control
    /// plane that did not answer, `unsupported` a machine that carries only its own ports, `not-found` a name the
    /// machine's resolver does not know, `forbidden` an address a tunnel may not end at. Nil for an established
    /// tunnel and for an answer that names no reason.
    static func refusal(_ head: Data) -> LoopbackTunnelFailure? {
        guard !isEstablished(head), let text = String(data: head, encoding: .utf8) else { return nil }
        let reason = text.components(separatedBy: "\r\n").dropFirst().lazy.compactMap { line -> String? in
            guard let separator = line.firstIndex(of: ":"), line[..<separator].lowercased() == "x-cmux-reason" else { return nil }
            return line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces).lowercased()
        }.first
        switch reason {
        case "refused": return .refused
        case "unreachable": return .unavailable("Cloud machine did not answer")
        case "unsupported": return .unsupported
        case "not-found": return .other("The machine found no address for that name")
        case "forbidden": return .portNotAllowed
        default: return nil
        }
    }

    private static func isEstablished(_ head: Data) -> Bool {
        guard let text = String(data: head, encoding: .utf8), let first = text.components(separatedBy: "\r\n").first else {
            return false
        }
        let parts = first.split(separator: " ", omittingEmptySubsequences: true)
        return parts.count >= 2 && parts[0].starts(with: "HTTP/1.") && parts[1] == "200"
    }

    private static func authenticationCode(secret: String, message: String) -> String {
        HexEncoding.lowercase(HMAC<SHA256>.authenticationCode(
            for: Data(message.utf8),
            using: SymmetricKey(data: Data(secret.utf8))
        ))
    }

    private static func hasValidServerProof(_ head: Data, secret: String, message: String) -> Bool {
        guard let text = String(data: head, encoding: .utf8),
              let line = text.components(separatedBy: "\r\n").dropFirst().first(where: {
                  $0.split(separator: ":", maxSplits: 1).first?.lowercased() == "proxy-authentication-info"
              }),
              let separator = line.firstIndex(of: ":")
        else { return false }
        let value = String(line[line.index(after: separator)...]).trimmingCharacters(in: .whitespaces)
        guard value.hasPrefix("CMUX "), let proof = Self.hexBytes(String(value.dropFirst(5))) else {
            return false
        }
        return HMAC<SHA256>.isValidAuthenticationCode(
            proof,
            authenticating: Data(message.utf8),
            using: SymmetricKey(data: Data(secret.utf8))
        )
    }

    private static func hexBytes(_ value: String) -> [UInt8]? {
        guard value.count == 64, value.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(value.count / 2)
        var index = value.startIndex
        while index < value.endIndex {
            let next = value.index(index, offsetBy: 2)
            guard let byte = UInt8(value[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }
}
