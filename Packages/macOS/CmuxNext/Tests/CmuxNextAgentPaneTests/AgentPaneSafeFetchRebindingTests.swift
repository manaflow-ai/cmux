import CmuxEgress
import Foundation
import Network
import CmuxNextCompat
@testable import CmuxNextRemoteFetch
import Testing
@testable import CmuxNextAgentPane

/// cx-e9t, at the network boundary: a reply image URL whose name answers a public address when
/// the fetch checks it, and a private one at any later lookup (a DNS rebinding), must never reach
/// the private listener. The private listener is a real TCP listener on 127.0.0.1; it counts
/// every connection it accepts.
@Suite(.serialized)
struct AgentPaneSafeFetchRebindingTests {
    /// A TCP listener on 127.0.0.1 that accepts, counts and closes every connection.
    final class PrivateListener: @unchecked Sendable { // crash-allow: test support; the state holds the lock
        private let listener: NWListener
        private let queue = DispatchQueue(label: "cx-e9t.private-listener")
        /// Accepted connections, and whether `start` has answered.
        private let state = Mutex((accepted: 0, answered: false))

        init() throws {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
            listener = try NWListener(using: parameters)
        }

        var count: Int { state.withLock { $0.accepted } }

        /// Starts the listener and returns its port once it is ready.
        func start() async throws -> UInt16 {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<UInt16, any Error>) in
                listener.newConnectionHandler = { [self] connection in
                    state.withLock { $0.accepted += 1 }
                    connection.cancel()
                }
                listener.stateUpdateHandler = { [self] update in
                    let port: UInt16?
                    let failure: (any Error)?
                    switch update {
                    case .ready: (port, failure) = (listener.port?.rawValue, nil)
                    case .failed(let error): (port, failure) = (nil, error)
                    default: return
                    }
                    let first = state.withLock { state -> Bool in
                        defer { state.answered = true }
                        return !state.answered
                    }
                    guard first else { return }
                    if let port { continuation.resume(returning: port) } else { continuation.resume(throwing: failure ?? CancellationError()) }
                }
                listener.start(queue: queue)
            }
        }

        func stop() { listener.cancel() }
    }

    /// A DNS stub that answers a public address at the first lookup and 127.0.0.1 at every later
    /// one, and counts the lookups.
    nonisolated final class RebindingResolver: RemoteAddressResolving, @unchecked Sendable { // crash-allow: test support; the count holds the lock
        private let lookups = Mutex(0)

        var count: Int { lookups.withLock { $0 } }

        func resolve(_ host: String) async throws -> [RemoteAddress] {
            let first = lookups.withLock { count -> Bool in
                count += 1
                return count == 1
            }
            return [first ? .v4([1, 1, 1, 1]) : .v4([127, 0, 0, 1])]
        }
    }

    @Test func aRebindingAnswerNeverReachesThePrivateListener() async throws {
        let listener = try PrivateListener()
        let port = try await listener.start()
        defer { listener.stop() }

        // The check's lookup says public; every later lookup says 127.0.0.1.
        let dns = RebindingResolver()
        var fetch = AgentPaneSafeFetch()
        fetch.guarded.resolver = dns
        fetch.guarded.timeout = .seconds(3)
        // `127.1` is a name to the fetch (not a canonical literal) and the stub answers it; a
        // transport that connected by name would hand it to the system resolver, which turns it
        // into 127.0.0.1, the private listener.
        // The egress gate (#54026) judges the name before DNS and refuses an unlisted one; this test is
        // about what comes after it, so the name is let through as a host the person named.
        CmuxEgress.allowNamed("127.1")
        let result = await fetch.fetch(try #require(URL(string: "https://127.1:\(port)/a.png")))

        #expect((try? result.get()) == nil)
        #expect(listener.count == 0, "the fetch connected to the private listener after its check said public")
        #expect(dns.count == 1, "the fetch looked the name up again after its check")
    }

    @Test func pinnedTransportEncodeDropsCRLFAndMalformedHeaders() throws {
        // Swift treats "\r\n" as one Character grapheme cluster, so String.contains("\r")
        // and String.contains("\n") both return false for CRLF injection strings.
        let request = RemoteFetchRequest(
            address: .v4([93, 184, 216, 34]),
            host: "example.com",
            port: 443,
            target: "/image.png",
            headers: [
                "Host": "example.com",
                "Accept": "image/*",
                "X-CRLF-Value": "ok\r\nX-Injected: evil",
                "X-CR-Value": "ok\revil",
                "X-LF-Value": "ok\nevil",
                "X-Nul-Value": "ok\0evil",
                "X-CRLF-Name\r\nInjected": "val",
                "Bad:Name": "val",
                "": "val",
            ]
        )
        let encoded = try #require(String(data: PinnedTLSTransport.encode(request), encoding: .utf8))
        #expect(encoded == "GET /image.png HTTP/1.1\r\nAccept: image/*\r\nHost: example.com\r\n\r\n")
    }
}

@Suite struct RemoteFetchRuntimeParityTests {
    private static func referenceImageType(_ value: String?) -> String? {
        guard let base = value?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased(),
              RemoteImagePolicy.imageTypes.contains(base) else { return nil }
        return base
    }

    private static func referenceEncode(_ url: URL) -> String {
        Data(url.absoluteString.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func referenceDecode(_ component: String) -> URL? {
        var text = component.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while text.count % 4 != 0 { text += "=" }
        guard let data = Data(base64Encoded: text), let string = String(data: data, encoding: .utf8) else { return nil }
        return URL(string: string)
    }

    @Test func imageTypeMatchesReferenceAcrossEdgeCases() {
        let cases: [String?] = [
            nil, "", "   ", ";", ";;;", ";image/png", ";; image/JPEG ; charset=utf-8",
            "image/png", "IMAGE/PNG", "  Image/WebP\t; quality=80", "image/svg+xml; charset=utf-8",
            "image/vnd.microsoft.icon", "IMAGE/VND.MICROSOFT.ICON; foo=bar", "image/x-icon",
            "image/gif", "image/bmp", "image/avif", "image/apng", "image/tiff", "text/html",
            "application/octet-stream", "\u{00A0}image/png", "image/png\u{00A0}", "image/png;extra",
            "image/p\u{00F1}g", "imAge/jPeG",
        ]
        for input in cases {
            #expect(RemoteImagePolicy.imageType(input) == Self.referenceImageType(input), "input=\(String(describing: input))")
        }
    }

    @Test func base64URLCodecMatchesReferenceAcrossLengthsAndMalformedInputs() {
        let urls = [
            "https://a.co/x",
            "https://a.co/xy",
            "https://a.co/xyz",
            "https://cdn.example.com/path/to/image+1/2?a=b&c=d#frag",
            "https://raw.githubusercontent.com/user/repo/main/a%20b/c~d_e-f.png?token=abc+def/ghi=",
            "https://example.com/" + String(repeating: "a", count: 5000),
        ].compactMap(URL.init(string:))
        for url in urls {
            let encoded = RemoteImagePolicy.encode(url)
            #expect(encoded == Self.referenceEncode(url))
            #expect(RemoteImagePolicy.decode(encoded) == url)
            #expect(RemoteImagePolicy.decode(encoded) == Self.referenceDecode(encoded))
        }
        let rawInputs = [
            "", "a", "ab", "abc", "abcd", "ab==", "a===", "====", "aHR0cHM6Ly9leGFtcGxlLmNvbQ==",
            "aHR0cHM6Ly9leGFtcGxlLmNvbQ", "not!valid!base64", "////", "----", "____", "aHR0cHM6Ly9hLmNvLw=a",
            "aHR0cHM6Ly9leGFtcGxlLmNvbS8/YQ", "éééé", "AB", "ABC",
        ]
        for raw in rawInputs {
            #expect(RemoteImagePolicy.decode(raw) == Self.referenceDecode(raw), "raw=\(raw)")
        }
    }

    @Test func replyReaderHeaderAndChunkedHelpersMatchReference() throws {
        let blocks: [(String, Int)] = [
            ("HTTP/1.1 200 OK\r\nContent-Type: image/png\r\nContent-Length: 10\r\n\r\n", 1),
            ("HTTP/1.1 200 OK\r\ncontent-length: 10\r\nCONTENT-LENGTH: 10\r\n\r\n", 2),
            ("HTTP/1.1 200 OK\r\nX-Content-Length: 10\r\nContent-Length: 42\r\n\r\n", 1),
            ("Content-Length: 5\r\nContent-Length: 5\r\n", 2),
            ("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n", 0),
        ]
        for (block, expected) in blocks {
            let data = Data(block.utf8)
            let actual = RemoteFetchReplyReader.countContentLengthHeaders(in: data)
            #expect((actual > 1) == (expected > 1), "block=\(block)")
            if expected <= 1 { #expect(actual == expected) }
        }
        #expect(RemoteFetchReplyReader.isChunkedTransferCoding("  Chunked \t"))
        #expect(!RemoteFetchReplyReader.isChunkedTransferCoding("gzip, chunked"))
        for enc in ["identity", "GZIP", " x-gzip ", "\tDeflate", "BR"] {
            #expect(RemoteFetchReplyReader.isAllowedContentEncoding(enc))
        }
        #expect(!RemoteFetchReplyReader.isAllowedContentEncoding("zstd"))
        #expect(RemoteFetchReplyReader.parseContentLength(" 12345 ") == 12345)
        #expect(RemoteFetchReplyReader.parseContentLength("0") == 0)
        #expect(RemoteFetchReplyReader.parseContentLength("-1") == nil)
        #expect(RemoteFetchReplyReader.parseContentLength("1234567890123") == nil)
        #expect(RemoteFetchReplyReader.parseContentLength("12a") == nil)

        // Chunked body streaming across arbitrary split boundaries with extensions and trailers.
        let payload = String(repeating: "0123456789abcdef", count: 600) // 9600 bytes
        let wire = "4 ;ext=1\r\nhead\r\n2580\r\n" + payload + "\r\n0\r\nX-Trailer: ok\r\n\r\n"
        let wireData = Data(wire.utf8)
        for step in [1, 7, 128, 4096, wireData.count] {
            var decoder = RemoteFetchChunkedBody(maximumBody: 32 * 1024)
            var idx = 0
            var done = false
            while idx < wireData.count {
                let next = min(idx + step, wireData.count)
                done = try decoder.append(wireData[idx..<next])
                idx = next
            }
            #expect(done)
            #expect(decoder.isComplete)
            #expect(decoder.output == Data(("head" + payload).utf8))
        }
    }

    @Test func addressClassificationAndGuardedHostRulesMatchReference() {
        let addrCases: [(String, Bool)] = [
            ("93.184.216.34", true), ("127.0.0.1", false), ("10.0.0.1", false), ("100.64.0.1", false),
            ("172.16.0.1", false), ("192.168.1.1", false), ("198.51.100.1", false), ("224.0.0.1", false),
            ("::ffff:93.184.216.34", true), ("::ffff:127.0.0.1", false), ("::ffff:10.0.0.1", false),
            ("64:ff9b::93.184.216.34", true), ("64:ff9b::192.168.1.1", false),
            ("2002:5db8:d822::1", true), ("2002:0a00:0001::1", false),
            ("2606:2800:220:1:248:1893:25c8:1946", true), ("fd7a:115c:a1e0::1", false),
            ("fe80::1", false), ("2001:db8::1", false), ("::1", false),
        ]
        for (literal, expected) in addrCases {
            #expect(RemoteAddress(literal: literal)?.isPublic == expected, "literal=\(literal)")
        }
        #expect(RemoteAddress(literal: "fe80::1%en0") == nil)

        let urlCases: [(String, Bool, String?)] = [
            ("HTTPS://CDN.Example.COM/img.png", true, "cdn.example.com"),
            ("https://example.com./img.png", true, "example.com."),
            ("https://localhost/a.png", false, "localhost"),
            ("https://localhost./a.png", false, "localhost."),
            ("https://foo.localhost/a.png", false, "foo.localhost"),
            ("https://nas.local/a.png", false, "nas.local"),
            ("https://svc.internal./a.png", false, "svc.internal."),
            ("http://example.com/a.png", false, "example.com"),
            ("https://user:pass@example.com/a.png", false, "example.com"),
            ("https://[2606:2800:220:1:248:1893:25c8:1946]/a.png", true, "2606:2800:220:1:248:1893:25c8:1946"),
            ("https://[::1]/a.png", false, "::1"),
        ]
        for (raw, allowed, expectedHost) in urlCases {
            let url = URL(string: raw)!
            #expect(GuardedRemoteFetch.allows(url) == allowed, "raw=\(raw)")
            #expect(GuardedRemoteFetch.host(of: url) == expectedHost, "raw=\(raw)")
        }
    }
}
