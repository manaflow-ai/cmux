#if os(iOS)
import CryptoKit
import Foundation
import Network
import Testing
import WebKit

/// Simulator acceptance probe for a possible app-bound replacement for the iPhone's
/// unauthenticated localhost forwarder. This intentionally changes no production behavior.
@MainActor @Suite struct LoopbackHTTPAuthProbeTests {
    @Test func webKitKeepsProxyAndOriginCredentialsSeparate() async throws {
        let proxy = try ProbeProxy()
        defer { proxy.stop() }
        let port = try #require(proxy.port)

        let store = WKWebsiteDataStore.nonPersistent()
        var route = ProxyConfiguration(httpCONNECTProxy: .hostPort(
            host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!))
        route.matchDomains = ["localhost", "127.0.0.1", "::1"]
        route.allowFailover = false
        route.applyCredential(username: "cmux-probe", password: "only-this-test")
        store.proxyConfigurations = [route]

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        let webView = WKWebView(frame: .init(x: 0, y: 0, width: 320, height: 480), configuration: configuration)
        let origin = ProbeOriginCredential()
        webView.navigationDelegate = origin
        // Nothing listens on this origin port: any successful request must have gone through
        // the configured proxy. The target port itself carries no authority.
        webView.load(URLRequest(url: URL(string: "http://localhost:45679/")!))

        try await Task.sleep(for: .seconds(12))
        let events = proxy.events
        #expect(events.contains("proxy-auth"), "WebKit must authenticate to the local proxy: \(events)")
        for path in ["/", "/asset", "/api", "/redirect", "/final", "/basic", "/ws"] {
            #expect(events.contains("path:\(path)"), "WebKit must proxy \(path): \(events)")
        }
        #expect(events.contains("origin-auth"), "Origin Basic auth must survive the proxy: \(events)")
        #expect(events.contains("ws-upgrade"), "The WebSocket upgrade must reach the proxy: \(events)")
        #expect(events.contains("ws-frame"), "The WebSocket must carry a response frame: \(events)")
    }
}

@MainActor private final class ProbeOriginCredential: NSObject, WKNavigationDelegate {
    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge,
                 completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodHTTPBasic,
           challenge.protectionSpace.realm == "probe-origin" {
            completionHandler(.useCredential, URLCredential(user: "origin", password: "mac-password", persistence: .none))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}

private final class ProbeProxy: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "cmux.ios.proxy-probe")
    private let lock = NSLock()
    private var recorded: [String] = []
    private var readyPort: UInt16?

    var port: UInt16? { lock.withLock { readyPort } }
    var events: [String] { lock.withLock { recorded } }

    init() throws {
        var parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.lock.withLock { self.readyPort = self.listener.port?.rawValue }
                ready.signal()
            case .failed:
                ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.handle(connection) }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, port != nil else {
            listener.cancel()
            throw ProbeError.listenerUnavailable
        }
    }

    func stop() { listener.cancel() }

    private func record(_ event: String) { lock.withLock { recorded.append(event) } }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        readHead(connection) { [weak self] head in
            guard let self, let head else { connection.cancel(); return }
            guard head.firstLine.hasPrefix("CONNECT ") else {
                self.record("not-connect:\(head.firstLine)")
                connection.cancel()
                return
            }
            let expected = "Basic " + Data("cmux-probe:only-this-test".utf8).base64EncodedString()
            guard head.header("proxy-authorization") == expected else {
                self.record("proxy-challenge")
                self.send("HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"cmux-probe\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", on: connection, close: true)
                return
            }
            self.record("proxy-auth")
            self.send("HTTP/1.1 200 Connection Established\r\n\r\n", on: connection) {
                self.readHead(connection) { [weak self] tunneled in
                    guard let self, let tunneled else { connection.cancel(); return }
                    self.respond(to: tunneled, on: connection)
                }
            }
        }
    }

    private func respond(to head: ProbeHead, on connection: NWConnection) {
        let path = head.firstLine.split(separator: " ").dropFirst().first.map(String.init) ?? "?"
        record("path:\(path)")
        if path == "/ws" {
            guard let key = head.header("sec-websocket-key") else { connection.cancel(); return }
            record("ws-upgrade")
            let digest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
            let accept = Data(digest).base64EncodedString()
            send("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n", on: connection) { [weak self] in
                connection.send(content: Data([0x81, 0x02, 0x6f, 0x6b]), completion: .contentProcessed { _ in
                    self?.record("ws-frame")
                    connection.cancel()
                })
            }
            return
        }
        if path == "/redirect" {
            sendResponse(status: "302 Found", headers: "Location: /final\r\n", body: "", on: connection)
            return
        }
        if path == "/basic" || path == "/" {
            let expected = "Basic " + Data("origin:mac-password".utf8).base64EncodedString()
            if head.header("authorization") == expected {
                record("origin-auth")
                if path == "/basic" {
                    sendResponse(status: "200 OK", headers: "", body: "basic-ok", on: connection)
                    return
                }
            } else {
                sendResponse(status: "401 Unauthorized", headers: "WWW-Authenticate: Basic realm=\"probe-origin\"\r\n", body: "", on: connection)
                return
            }
        }
        if path == "/" {
            let body = """
            <!doctype html><link rel="stylesheet" href="/asset">
            <script>
            Promise.all(['/api','/redirect','/basic'].map(p => fetch(p)));
            const ws = new WebSocket('ws://localhost:45679/ws');
            ws.onmessage = () => ws.close();
            </script>
            """
            sendResponse(status: "200 OK", headers: "Content-Type: text/html\r\n", body: body, on: connection)
            return
        }
        sendResponse(status: "200 OK", headers: "Content-Type: text/plain\r\n", body: "ok", on: connection)
    }

    private func sendResponse(status: String, headers: String, body: String, on connection: NWConnection) {
        send("HTTP/1.1 \(status)\r\n\(headers)Content-Length: \(Data(body.utf8).count)\r\nConnection: close\r\n\r\n\(body)", on: connection, close: true)
    }

    private func send(_ text: String, on connection: NWConnection, close: Bool = false,
                      then: (@Sendable () -> Void)? = nil) {
        connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in
            if close { connection.cancel() } else { then?() }
        })
    }

    private func readHead(_ connection: NWConnection, then: @escaping @Sendable (ProbeHead?) -> Void) {
        readHead(connection, bytes: Data(), then: then)
    }

    private func readHead(_ connection: NWConnection, bytes: Data, then: @escaping @Sendable (ProbeHead?) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, done, error in
            let accumulated = bytes + (data ?? Data())
            if let end = accumulated.range(of: Data("\r\n\r\n".utf8)) {
                then(ProbeHead(Data(accumulated[..<end.upperBound])))
            } else if done || error != nil || accumulated.count > 64 * 1024 {
                then(nil)
            } else {
                self?.readHead(connection, bytes: accumulated, then: then)
            }
        }
    }
}

private struct ProbeHead: Sendable {
    let lines: [String]
    init(_ data: Data) { lines = (String(data: data, encoding: .utf8) ?? "").components(separatedBy: "\r\n") }
    var firstLine: String { lines.first ?? "" }
    func header(_ name: String) -> String? {
        lines.dropFirst().first { $0.lowercased().hasPrefix(name + ":") }?
            .split(separator: ":", maxSplits: 1).last.map { $0.trimmingCharacters(in: .whitespaces) }
    }
}

private enum ProbeError: Error { case listenerUnavailable }
#endif
