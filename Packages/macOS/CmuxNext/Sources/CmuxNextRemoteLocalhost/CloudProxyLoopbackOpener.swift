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
            if let endOffset = ProxyRequestHead.findHeaderEnd(in: buffer) {
                let end = buffer.index(buffer.startIndex, offsetBy: endOffset + 4)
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
        guard !isEstablished(head), isValidUTF8(head) else { return nil }
        let reason: String? = head.withUnsafeBytes { raw in
            let buf = raw.bindMemory(to: UInt8.self)
            guard let slice = headerValueBytes(in: buf, lowerName: "x-cmux-reason") else { return nil }
            var lo = slice.0, hi = slice.1
            var isASCII = true, k = lo
            while k < hi { if buf[k] >= 0x80 { isASCII = false; break }; k &+= 1 }
            if !isASCII {
                return String(decoding: UnsafeBufferPointer(rebasing: buf[lo..<hi]), as: UTF8.self)
                    .trimmingCharacters(in: .whitespaces).lowercased()
            }
            while lo < hi && (buf[lo] == 0x20 || buf[lo] == 0x09) { lo &+= 1 }
            while hi > lo && (buf[hi &- 1] == 0x20 || buf[hi &- 1] == 0x09) { hi &-= 1 }
            if sliceEqualsCI(buf, lo, hi, "refused") { return "refused" }
            if sliceEqualsCI(buf, lo, hi, "unreachable") { return "unreachable" }
            if sliceEqualsCI(buf, lo, hi, "unsupported") { return "unsupported" }
            if sliceEqualsCI(buf, lo, hi, "not-found") { return "not-found" }
            if sliceEqualsCI(buf, lo, hi, "forbidden") { return "forbidden" }
            return nil
        }
        switch reason {
        case "refused": return .refused
        case "unreachable": return .unavailable("Cloud machine did not answer")
        case "unsupported": return .unsupported
        case "not-found": return .other("The machine found no address for that name")
        case "forbidden": return .portNotAllowed
        default: return nil
        }
    }

    static func isEstablished(_ head: Data) -> Bool {
        guard isValidUTF8(head) else { return false }
        return head.withUnsafeBytes { raw in
            let buf = raw.bindMemory(to: UInt8.self)
            let lineEnd = nextCRLF(in: buf, from: 0, limit: buf.count)
            var i = 0
            while i < lineEnd && buf[i] == 0x20 { i &+= 1 }
            let p0Start = i
            while i < lineEnd && buf[i] != 0x20 { i &+= 1 }
            let p0End = i
            guard p0End &- p0Start >= 7,
                  buf[p0Start] == 0x48 && buf[p0Start &+ 1] == 0x54 && buf[p0Start &+ 2] == 0x54
                  && buf[p0Start &+ 3] == 0x50 && buf[p0Start &+ 4] == 0x2F && buf[p0Start &+ 5] == 0x31
                  && buf[p0Start &+ 6] == 0x2E else { return false }
            while i < lineEnd && buf[i] == 0x20 { i &+= 1 }
            let p1Start = i
            while i < lineEnd && buf[i] != 0x20 { i &+= 1 }
            return i &- p1Start == 3 && buf[p1Start] == 0x32 && buf[p1Start &+ 1] == 0x30 && buf[p1Start &+ 2] == 0x30
        }
    }

    private static func authenticationCode(secret: String, message: String) -> String {
        HexEncoding.lowercase(HMAC<SHA256>.authenticationCode(
            for: Data(message.utf8),
            using: SymmetricKey(data: Data(secret.utf8))
        ))
    }

    static func hasValidServerProof(_ head: Data, secret: String, message: String) -> Bool {
        guard isValidUTF8(head) else { return false }
        let proof: [UInt8]? = head.withUnsafeBytes { raw in
            let buf = raw.bindMemory(to: UInt8.self)
            guard let slice = headerValueBytes(in: buf, lowerName: "proxy-authentication-info") else { return nil }
            var lo = slice.0, hi = slice.1
            var isASCII = true, k = lo
            while k < hi { if buf[k] >= 0x80 { isASCII = false; break }; k &+= 1 }
            if !isASCII {
                let value = String(decoding: UnsafeBufferPointer(rebasing: buf[lo..<hi]), as: UTF8.self)
                    .trimmingCharacters(in: .whitespaces)
                guard value.hasPrefix("CMUX ") else { return nil }
                return Self.hexBytes(String(value.dropFirst(5)))
            }
            while lo < hi && (buf[lo] == 0x20 || buf[lo] == 0x09) { lo &+= 1 }
            while hi > lo && (buf[hi &- 1] == 0x20 || buf[hi &- 1] == 0x09) { hi &-= 1 }
            guard hi &- lo == 69,
                  buf[lo] == 0x43 && buf[lo &+ 1] == 0x4D && buf[lo &+ 2] == 0x55
                  && buf[lo &+ 3] == 0x58 && buf[lo &+ 4] == 0x20 else { return nil }
            return decodeHex64(buf, start: lo &+ 5)
        }
        guard let proof else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(
            proof,
            authenticating: Data(message.utf8),
            using: SymmetricKey(data: Data(secret.utf8))
        )
    }

    static func hexBytes(_ value: String) -> [UInt8]? {
        if let fast = value.utf8.withContiguousStorageIfAvailable({ buf -> [UInt8]? in
            guard buf.count == 64 else { return nil }
            return decodeHex64(buf, start: 0)
        }) { return fast }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(32)
        var it = value.utf8.makeIterator()
        for _ in 0..<32 {
            guard let b0 = it.next(), let hi = lowerHexNibble(b0),
                  let b1 = it.next(), let lo = lowerHexNibble(b1) else { return nil }
            bytes.append((hi << 4) | lo)
        }
        return it.next() == nil ? bytes : nil
    }

    @inline(__always)
    private static func lowerHexNibble(_ b: UInt8) -> UInt8? {
        if b >= 0x30 && b <= 0x39 { return b &- 0x30 }
        if b >= 0x61 && b <= 0x66 { return b &- 0x57 }
        return nil
    }

    private static func decodeHex64(_ buf: UnsafeBufferPointer<UInt8>, start: Int) -> [UInt8]? {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(32)
        var i = start
        let end = start &+ 64
        while i < end {
            guard let hi = lowerHexNibble(buf[i]), let lo = lowerHexNibble(buf[i &+ 1]) else { return nil }
            bytes.append((hi << 4) | lo)
            i &+= 2
        }
        return bytes
    }

    @inline(__always)
    private static func isValidUTF8(_ data: Data) -> Bool {
        let isASCII = data.withUnsafeBytes { raw -> Bool in
            let buf = raw.bindMemory(to: UInt8.self)
            var i = 0
            while i < buf.count { if buf[i] >= 0x80 { return false }; i &+= 1 }
            return true
        }
        return isASCII || String(data: data, encoding: .utf8) != nil
    }

    @inline(__always)
    private static func nextCRLF(in buf: UnsafeBufferPointer<UInt8>, from start: Int, limit: Int) -> Int {
        var i = start
        while i &+ 1 < limit {
            if buf[i] == 0x0D && buf[i &+ 1] == 0x0A { return i }
            i &+= 1
        }
        return limit
    }

    @inline(__always)
    private static func sliceEqualsCI(_ buf: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int, _ lowerLit: StaticString) -> Bool {
        let len = lowerLit.utf8CodeUnitCount
        guard end &- start == len else { return false }
        let ptr = lowerLit.utf8Start
        var i = 0
        while i < len {
            let b = buf[start &+ i]
            let lb = (b >= 0x41 && b <= 0x5A) ? (b &+ 0x20) : b
            if lb != ptr[i] { return false }
            i &+= 1
        }
        return true
    }

    private static func headerValueBytes(in buf: UnsafeBufferPointer<UInt8>, lowerName: StaticString) -> (Int, Int)? {
        let n = buf.count
        let firstEnd = nextCRLF(in: buf, from: 0, limit: n)
        var pos = firstEnd &+ 2
        while pos < n {
            let lineEnd = nextCRLF(in: buf, from: pos, limit: n)
            var colon = -1, k = pos
            while k < lineEnd { if buf[k] == 0x3A { colon = k; break }; k &+= 1 }
            if colon > pos && sliceEqualsCI(buf, pos, colon, lowerName) {
                return (colon &+ 1, lineEnd)
            }
            if lineEnd == n { break }
            pos = lineEnd &+ 2
        }
        return nil
    }
}
