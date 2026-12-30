import CryptoKit
import Foundation
import Testing
@testable import CmuxNextRemoteLocalhost

@Suite("Wave45B RemoteLocalhost Runtime Parity")
nonisolated struct Wave45BRemoteLocalhostRuntimeParityTests {
    private static func refEscape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func refOriginHead(_ head: ProxyRequestHead) -> Data {
        let dropped: Set<String> = ["proxy-authorization", "proxy-connection", "connection", "keep-alive"]
        var text = "\(head.method) \(head.path) \(head.version)\r\n"
        for (name, value) in head.headers where !dropped.contains(name.lowercased()) {
            text += "\(name): \(value)\r\n"
        }
        text += "Connection: close\r\n\r\n"
        return Data(text.utf8)
    }

    private static func refParse(_ buffer: Data) throws(ProxyRequestHead.ParseError) -> (ProxyRequestHead, Int) {
        guard let end = buffer.firstRange(of: Data("\r\n\r\n".utf8)) else {
            throw buffer.count > ProxyRequestHead.maxBytes ? .tooLarge : .incomplete
        }
        let consumed = end.upperBound - buffer.startIndex
        guard consumed <= ProxyRequestHead.maxBytes else { throw .tooLarge }
        guard let text = String(data: buffer[buffer.startIndex..<end.lowerBound], encoding: .utf8) else {
            throw .malformed("head is not UTF-8")
        }
        var lines = text.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
        guard requestLine.count == 3 else { throw .malformed("request line") }
        let method = String(requestLine[0]), target = String(requestLine[1]), version = String(requestLine[2])
        guard version == "HTTP/1.1" || version == "HTTP/1.0" else { throw .malformed("version \(version)") }
        var headers: [(String, String)] = []
        for line in lines {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex else { throw .malformed("header") }
            let name = String(line[..<colon])
            guard !name.contains(" "), !name.contains("\t") else { throw .malformed("header name") }
            headers.append((name, line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)))
        }
        if method == "CONNECT" {
            let host: Substring, portText: Substring?
            if target.hasPrefix("[") {
                guard let close = target.firstIndex(of: "]") else { throw .malformed("authority") }
                host = target[target.index(after: target.startIndex)..<close]
                let rest = target[target.index(after: close)...]
                portText = rest.hasPrefix(":") ? rest.dropFirst() : (rest.isEmpty ? nil : rest)
            } else {
                let parts = target.split(separator: ":", omittingEmptySubsequences: false)
                guard parts.count <= 2 else { throw .malformed("authority") }
                host = parts[0]
                portText = parts.count == 2 ? parts[1] : nil
            }
            guard !host.isEmpty else { throw .malformed("authority host") }
            guard let port = portText.flatMap({ UInt16($0) }), port != 0 else { throw .malformed("authority port") }
            return (ProxyRequestHead(kind: .connect, method: method, host: String(host), port: port, path: "",
                                     version: version, headers: headers), consumed)
        }
        guard let components = URLComponents(string: target), let scheme = components.scheme?.lowercased() else {
            throw .malformed("absolute-form target")
        }
        guard scheme == "http" else { throw .unsupportedScheme(scheme) }
        guard let rawHost = components.percentEncodedHost, !rawHost.isEmpty else { throw .malformed("host") }
        let port = components.port ?? 80
        guard (1...65535).contains(port) else { throw .malformed("port") }
        var path = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        if let query = components.percentEncodedQuery { path += "?" + query }
        let host = rawHost.hasPrefix("[") ? String(rawHost.dropFirst().dropLast()) : rawHost
        return (ProxyRequestHead(kind: .forward, method: method, host: host, port: UInt16(port), path: path,
                                 version: version, headers: headers), consumed)
    }

    private static func refRefusal(_ head: Data) -> LoopbackTunnelFailure? {
        guard !refIsEstablished(head), let text = String(data: head, encoding: .utf8) else { return nil }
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

    private static func refIsEstablished(_ head: Data) -> Bool {
        guard let text = String(data: head, encoding: .utf8), let first = text.components(separatedBy: "\r\n").first else {
            return false
        }
        let parts = first.split(separator: " ", omittingEmptySubsequences: true)
        return parts.count >= 2 && parts[0].starts(with: "HTTP/1.") && parts[1] == "200"
    }

    private static func refHexBytes(_ value: String) -> [UInt8]? {
        guard value.count == 64, value.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { return nil }
        var bytes: [UInt8] = []
        var index = value.startIndex
        while index < value.endIndex {
            let next = value.index(index, offsetBy: 2)
            guard let byte = UInt8(value[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }

    @Test func proxyRequestHeadParseOriginAndEqualityParity() {
        let targets = [
            "http://localhost:3000/api/v1/items?limit=20&offset=0",
            "http://localhost/",
            "http://localhost",
            "http://localhost?foo=bar",
            "HTTP://127.0.0.1:8080/a/b/c",
            "http://sub.domain-1.local:65535/path.json",
            "http://[::1]:3000/v6?q=1",
            "http://localhost:3000/a%20b?x=1%262",
            "http://localhost:0/badport",
            "http://localhost:70000/overflow",
            "http://localhost:/emptyport",
            "https://localhost:3000/nope",
            "ftp://localhost/file",
            "not-a-url",
            "http:///nohost",
            "http://user:pass@localhost:3000/auth",
            "http://localhost:3000/path#frag",
        ]
        let headerSets = [
            "Host: localhost:3000\r\nProxy-Authorization: Basic abc\r\nConnection: keep-alive\r\nKeep-Alive: timeout=5\r\nProxy-Connection: keep-alive\r\nX-Custom:   val  \t",
            "Host: localhost\r\nPROXY-AUTHORIZATION: CMUX tok\r\nAccept: */*",
            "Host: localhost\r\nX-Unicode: \u{00A0}café\u{00A0}",
            "",
        ]
        var samples: [Data] = []
        for method in ["GET", "POST", "HEAD"] {
            for target in targets {
                for hdr in headerSets {
                    let body = hdr.isEmpty ? "" : "\r\n\(hdr)"
                    samples.append(Data("\(method) \(target) HTTP/1.1\(body)\r\n\r\nextra".utf8))
                }
            }
        }
        // CONNECT, HTTP/1.0, malformed, incomplete, oversized, non-UTF8
        let extraRaw: [String] = [
            "CONNECT localhost:443 HTTP/1.1\r\nHost: localhost:443\r\nProxy-Authorization: Basic xyz\r\n\r\n",
            "CONNECT [::1]:8443 HTTP/1.0\r\nHost: [::1]:8443\r\n\r\n",
            "CONNECT localhost:0 HTTP/1.1\r\n\r\n",
            "CONNECT localhost HTTP/1.1\r\n\r\n",
            "CONNECT [::1 HTTP/1.1\r\n\r\n",
            "GET http://localhost/ HTTP/2.0\r\n\r\n",
            "GET http://localhost/\r\n\r\n",
            "GET http://localhost/ HTTP/1.1\r\nBad Header: v\r\n\r\n",
            "GET http://localhost/ HTTP/1.1\r\n:empty\r\n\r\n",
            "GET http://localhost/ HTTP/1.1\r\nNoColon\r\n\r\n",
            "GET http://localhost/ HTTP/1.1\r\n",
        ]
        for s in extraRaw { samples.append(Data(s.utf8)) }
        samples.append(Data([0x47, 0x45, 0x54, 0x20, 0xFF, 0x20, 0x48, 0x54, 0x54, 0x50, 0x2F, 0x31, 0x2E, 0x31, 0x0D, 0x0A, 0x0D, 0x0A]))
        samples.append(Data(repeating: 0x41, count: ProxyRequestHead.maxBytes + 10))

        for sample in samples {
            var expectedRes: Result<(ProxyRequestHead, Int), ProxyRequestHead.ParseError>
            do { expectedRes = .success(try Self.refParse(sample)) } catch { expectedRes = .failure(error) }
            var actualRes: Result<(ProxyRequestHead, Int), ProxyRequestHead.ParseError>
            do { actualRes = .success(try ProxyRequestHead.parse(sample)) } catch { actualRes = .failure(error) }
            switch (expectedRes, actualRes) {
            case let (.success(e), .success(a)):
                #expect(a.0 == e.0)
                #expect(a.1 == e.1)
                #expect(a.0.originHead() == Self.refOriginHead(e.0))
                #expect(a.0.proxyAuthorization == e.0.headers.first { $0.name.caseInsensitiveCompare("Proxy-Authorization") == .orderedSame }?.value)
            case let (.failure(e), .failure(a)):
                #expect(a == e)
            default:
                Issue.record("Parse parity mismatch for sample of \(sample.count) bytes")
            }
        }
    }

    @Test func errorPageEscapeAndOpenerParity() {
        let texts = [
            "", "plain ascii text", "localhost:3000", "a & b < c > d \"e\"",
            "&&&&<<<<>>>>\"\"\"\"", "café & naïve <script>\"x\"</script>",
            String(repeating: "normal ", count: 40),
            String(repeating: "a<b>c&\"d\"", count: 20),
        ]
        for t in texts {
            #expect(ProxyErrorPage.escape(t) == Self.refEscape(t))
        }

        let statuses = ["HTTP/1.1 200 OK", "HTTP/1.0 200 Connection Established", "  HTTP/1.1   200  ", "HTTP/1.1 502 Bad Gateway", "HTTP/2 200 OK", "HTTP/1.1 2000 Weird"]
        let reasons: [String?] = [nil, "refused", "REFUSED", "  unreachable \t", "Unsupported", "not-found", "forbidden", "other", "\u{00A0}refused\u{00A0}"]
        for status in statuses {
            for reason in reasons {
                let hdr = reason.map { "X-CMUX-REASON: \($0)\r\n" } ?? ""
                let data = Data("\(status)\r\n\(hdr)Connection: close\r\n\r\n".utf8)
                #expect(CloudProxyLoopbackOpener.isEstablished(data) == Self.refIsEstablished(data))
                #expect(CloudProxyLoopbackOpener.refusal(data) == Self.refRefusal(data))
            }
        }
        let invalidUTF8 = Data([0x48, 0x54, 0x54, 0x50, 0x2F, 0x31, 0x2E, 0x31, 0x20, 0x32, 0x30, 0x30, 0xFF, 0x0D, 0x0A])
        #expect(CloudProxyLoopbackOpener.isEstablished(invalidUTF8) == false)
        #expect(CloudProxyLoopbackOpener.refusal(invalidUTF8) == nil)

        let secret = "test-secret", msg = "cmux-server-v1\nnonce\nlocalhost:3000"
        let mac = HMAC<SHA256>.authenticationCode(for: Data(msg.utf8), using: SymmetricKey(data: Data(secret.utf8)))
        let hex = mac.map { String(format: "%02x", $0) }.joined()
        let goodHead = Data("HTTP/1.1 200 OK\r\nProxy-Authentication-Info: CMUX \(hex)\r\n\r\n".utf8)
        let badHead = Data("HTTP/1.1 200 OK\r\nProxy-Authentication-Info: CMUX \(hex.uppercased())\r\n\r\n".utf8)
        #expect(CloudProxyLoopbackOpener.hasValidServerProof(goodHead, secret: secret, message: msg) == true)
        #expect(CloudProxyLoopbackOpener.hasValidServerProof(badHead, secret: secret, message: msg) == false)

        let hexCases = [
            hex, hex.uppercased(), String(repeating: "0", count: 64), String(repeating: "f", count: 64),
            String(repeating: "a", count: 63), String(repeating: "a", count: 65),
            String(repeating: "g", count: 64), "0123456789abcdef" + String(repeating: "a", count: 48), "",
        ]
        for h in hexCases {
            #expect(CloudProxyLoopbackOpener.hexBytes(h) == Self.refHexBytes(h))
        }
    }
}
