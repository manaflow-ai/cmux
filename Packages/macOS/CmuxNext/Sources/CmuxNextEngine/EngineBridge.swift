public import Foundation
public import WebKit
import os

nonisolated private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "engine-bridge")

/// The Swift side of the engine page bridge: the page's `cmuxEngine` message handler.
///
/// The engine page never opens a connection and never holds the engine's token (its CSP has
/// `connect-src 'none'`). It posts `open`, `send` and `close` for WebSockets and `http` for
/// requests; this bridge makes them to the engine with the bearer and answers through
/// `window.__cmuxEngineBridge.receive(message)`:
///
/// - page to host: `{type:"open", id, path}`, `{type:"send", id, data}`,
///   `{type:"close", id, code?, reason?}`, `{type:"http", id, method, path, headers, body?, bodyEncoding?}`,
///   `{type:"workspace", id}` (the folder a new chat in this pane opens in, ``workspaceFolder``)
/// - host to page: `{type:"open", id}`, `{type:"message", id, data}`, `{type:"close", id, code, reason}`,
///   `{type:"error", id, message?}`, `{type:"http", id, status, headers, body?, bodyEncoding?}`,
///   `{type:"workspace", id?, folder, fromWorkspace, pending}` (the answer; without an id, a change the host pushes)
///
/// Only the main frame of the engine page (``pageScheme``://``pageHost``) is served. Paths are
/// relative to the engine (`/ws?...`, `/api/...`); bodies, sockets and frames have caps. The
/// bridge closes every socket and request when ``uninstall()`` runs or the page goes away.
///
/// ```swift
/// let bridge = EngineBridge(source: engine)
/// bridge.install(on: webView)   // before the page loads
/// // ... when the view goes away:
/// bridge.uninstall()
/// ```
@MainActor
public final class EngineBridge: NSObject, WKScriptMessageHandler {
    /// The message handler's name (`window.webkit.messageHandlers.cmuxEngine`).
    public nonisolated static let handlerName = "cmuxEngine"
    /// The scheme and host of the only page the bridge serves.
    public nonisolated static let pageScheme = "cmux-agent"
    public nonisolated static let pageHost = "engine"

    /// Caps on what one page may ask for.
    public nonisolated struct Limits: Sendable {
        public var sockets = 16
        public var requests = 32
        /// The largest request body, after base64 decoding.
        public var requestBody = 8 << 20
        /// The largest response body the page gets; a larger one is answered 502.
        public var responseBody = 32 << 20
        /// The largest WebSocket message, either way.
        public var frame = 32 << 20
        public init() {}
    }

    private let source: any EngineConnectionSource
    private let limits: Limits
    private(set) weak var webView: WKWebView?
    private var session: URLSession?
    private var sockets: [String: Socket] = [:]
    private var socketIDs: [Int: String] = [:]
    /// Opens waiting for the engine or a bearer; a close before the connection drops the id here.
    private var pendingOpens: Set<String> = []
    private var requests: [String: Task<Void, Never>] = [:]
    lazy var hostCalls = EngineHostCalls(networkAccess: (source as? EngineService)?.networkAccess)

    private final class Socket {
        let task: URLSessionWebSocketTask
        let path: String
        var opened = false
        var closed = false
        let retried: Bool
        var receiver: Task<Void, Never>?
        init(task: URLSessionWebSocketTask, path: String, retried: Bool) {
            self.task = task
            self.path = path
            self.retried = retried
        }
    }

    /// The pane's workspace folder: where a new chat in this pane opens (the folder a terminal in the
    /// workspace uses), nil when the pane has none. The page gets the home folder then
    /// (``currentWorkspaceFolder()``), never a project picker.
    public var workspaceFolder: (@MainActor () -> String?)?
    /// True while the page must not open a new chat on its own: the pane has no workspace yet (a
    /// prewarmed pane: the page waits for ``workspaceFolderChanged()``), or the pane already holds a
    /// chat or page that the host opens.
    public var workspacePending: (@MainActor () -> Bool)?

    public init(source: any EngineConnectionSource, limits: Limits = Limits()) {
        self.source = source
        self.limits = limits
    }

    /// Adds the `cmuxEngine` handler to `webView`'s page world and answers into `webView`. Call it
    /// before the page loads: the page looks for the handler once, at boot.
    public func install(on webView: WKWebView) {
        self.webView = webView
        let controller = webView.configuration.userContentController
        controller.removeScriptMessageHandler(forName: Self.handlerName, contentWorld: .page)
        controller.add(self, contentWorld: .page, name: Self.handlerName)
        if session == nil {
            // The main queue keeps the events in order (an open before its close); the session's own
            // work, request bodies included, stays off the main thread.
            let events = EngineSocketEvents { [weak self] event in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.handle(event) } }
            }
            session = URLSession(configuration: Self.sessionConfiguration(), delegate: events, delegateQueue: nil)
        }
    }

    /// Closes every socket and request and removes the handler. The bridge can be installed again.
    public func uninstall() {
        for socket in sockets.values {
            socket.closed = true
            socket.receiver?.cancel()
            socket.task.cancel(with: .goingAway, reason: nil)
        }
        sockets.removeAll()
        socketIDs.removeAll()
        pendingOpens.removeAll()
        for request in requests.values { request.cancel() }
        requests.removeAll()
        hostCalls.cancelAll()
        session?.invalidateAndCancel()
        session = nil
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: Self.handlerName, contentWorld: .page)
        webView = nil
    }

    // MARK: - Page to host

    public func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let webView, message.webView === webView, Self.isEnginePage(message.frameInfo) else {
            logger.error("engine bridge refused a message from another frame or origin")
            return
        }
        guard let body = message.body as? [String: Any], let type = body["type"] as? String,
              let id = body["id"] as? String, Self.isValidID(id)
        else {
            logger.error("engine bridge refused a malformed message")
            return
        }
        switch type {
        case "open": open(id: id, path: body["path"] as? String)
        case "send": send(id: id, data: body["data"] as? String)
        case "close": close(id: id, code: (body["code"] as? NSNumber)?.intValue, reason: body["reason"] as? String)
        case "http": http(id: id, body: body)
        case "workspace": deliver(workspaceMessage(id: id))
        case "location": onLocation?(EnginePageLocation(body))
        default: otherMessage(type: type, id: id, body: body)
        }
    }

    /// True for the main frame of `cmux-agent://engine`.
    static func isEnginePage(_ frame: WKFrameInfo) -> Bool {
        let origin = frame.securityOrigin
        return frame.isMainFrame && origin.protocol.lowercased() == pageScheme && origin.host.lowercased() == pageHost
            && origin.port == 0
    }

    /// The folder a new chat opens in: ``workspaceFolder`` when it names an existing folder on this
    /// Mac, else the home folder. `fromWorkspace` says which.
    public func currentWorkspaceFolder() -> (folder: String, fromWorkspace: Bool) {
        if let folder = workspaceFolder?(), folder.hasPrefix("/") {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: folder, isDirectory: &isDirectory), isDirectory.boolValue {
                return (folder, true)
            }
        }
        return (FileManager.default.homeDirectoryForCurrentUser.path, false)
    }

    /// Tells the page the pane's folder may have changed (a prewarmed pane adopted by a workspace).
    /// The page moves an untouched new chat it opened to the new folder.
    public func workspaceFolderChanged() {
        deliver(workspaceMessage(id: nil))
    }

    private func workspaceMessage(id: String?) -> [String: Any] {
        let (folder, fromWorkspace) = currentWorkspaceFolder()
        var message: [String: Any] = ["type": "workspace", "folder": folder, "fromWorkspace": fromWorkspace,
                                      "pending": workspacePending?() == true]
        if let id { message["id"] = id }
        return message
    }

    /// Ids the page makes: letters, digits, `-` and `_`, 1 to 64 of them.
    static func isValidID(_ id: String) -> Bool {
        (1...64).contains(id.utf8.count) && id.utf8.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A) || byte == 0x2D || byte == 0x5F
        }
    }

    /// `path` on `base`, nil unless it is a relative path (`/x`, not `//x` or a full URL) that stays on
    /// `base`'s scheme, host and port.
    nonisolated static func engineURL(path: String, base: URL) -> URL? {
        guard path.hasPrefix("/"), !path.hasPrefix("//"), !path.contains("\\"),
              path.utf8.count <= 8192, !path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }),
              let url = URL(string: path, relativeTo: base)?.absoluteURL,
              url.scheme == base.scheme, url.host == base.host, url.port == base.port, url.user == nil
        else { return nil }
        return url
    }

    /// The socket URL without a `wsTicket` or `dpop` the page put in its query. The upgrade carries
    /// this engine's bearer instead, so a ticket the page holds (one already used, or one an SSH
    /// remote issued) never decides who the socket is. The engine reads the header when the query
    /// has no ticket.
    nonisolated static func withoutPageCredentials(_ url: URL) -> URL {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = parts.queryItems else { return url }
        let kept = items.filter { $0.name != "wsTicket" && $0.name != "dpop" }
        guard kept.count != items.count else { return url }
        parts.queryItems = kept.isEmpty ? nil : kept
        return parts.url ?? url
    }

    // MARK: - WebSockets

    private func open(id: String, path: String?, retried: Bool = false) {
        guard (sockets[id] == nil && !pendingOpens.contains(id)) || retried else { return fail(id: id, "socket id in use") }
        guard sockets.count + pendingOpens.count < limits.sockets || retried else { return fail(id: id, "too many sockets", close: true) }
        guard let path else { return fail(id: id, "missing path", close: true) }
        pendingOpens.insert(id)
        let source = source
        // task-owner: the open's one connection lookup; the socket it makes is kept in `sockets`
        Task { [weak self] in
            do {
                let endpoint = try await source.ready()
                let bearer = try await source.bearer(refresh: retried)
                self?.connect(id: id, path: path, endpoint: endpoint, bearer: bearer, retried: retried)
            } catch {
                guard let self, self.pendingOpens.remove(id) != nil else { return }
                self.fail(id: id, "engine unavailable", close: true)
            }
        }
    }

    private func connect(id: String, path: String, endpoint: EngineEndpoint, bearer: String, retried: Bool) {
        // A close or uninstall while the engine started: nothing to connect.
        guard pendingOpens.remove(id) != nil, let session, webView != nil else { return }
        guard let url = Self.engineURL(path: path, base: endpoint.wsBase).map(Self.withoutPageCredentials)
        else { return fail(id: id, "path refused", close: true) }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = limits.frame
        let socket = Socket(task: task, path: path, retried: retried)
        sockets[id] = socket
        socketIDs[task.taskIdentifier] = id
        task.resume()
    }

    private func send(id: String, data: String?) {
        guard let socket = sockets[id], socket.opened, !socket.closed else { return fail(id: id, "socket not open") }
        guard let data, data.utf8.count <= limits.frame else { return fail(id: id, "frame too large") }
        socket.task.send(.string(data)) { [weak self] error in
            guard error != nil else { return }
            // task-owner: one hop to report a failed send
            Task { @MainActor in self?.fail(id: id, "send failed") }
        }
    }

    private func close(id: String, code: Int?, reason: String?) {
        pendingOpens.remove(id)
        guard let socket = sockets[id] else {
            return deliver(["type": "close", "id": id, "code": code ?? 1000, "reason": reason ?? ""])
        }
        let closeCode = code.flatMap { URLSessionWebSocketTask.CloseCode(rawValue: $0) } ?? .normalClosure
        let reasonData = reason.map { Data($0.utf8.prefix(123)) }
        socket.task.cancel(with: closeCode, reason: reasonData)
        finishSocket(id: id, code: closeCode.rawValue, reason: reason ?? "")
    }

    private func handle(_ event: EngineSocketEvents.Event) {
        guard let id = socketIDs[event.taskIdentifier], let socket = sockets[id] else { return }
        switch event.kind {
        case .opened:
            socket.opened = true
            deliver(["type": "open", "id": id])
            socket.receiver = receive(id: id, task: socket.task)
        case .closed(let code, let reason):
            finishSocket(id: id, code: code, reason: reason)
        case .completed(let status):
            if !socket.opened, status == 401, !socket.retried {
                // The engine restarted or the bearer expired: one retry with a new exchange.
                socketIDs[event.taskIdentifier] = nil
                return open(id: id, path: socket.path, retried: true)
            }
            finishSocket(id: id, code: 1006, reason: "")
        }
    }

    /// Reads `task` until it fails and hands each message to the page, in order.
    private func receive(id: String, task: URLSessionWebSocketTask) -> Task<Void, Never> {
        Task { [weak self] in
            while let message = try? await task.receive() {
                guard let self else { return }
                switch message {
                case .string(let text):
                    self.deliver(["type": "message", "id": id, "data": text])
                case .data(let data):
                    // The page takes text frames; a binary one arrives as its UTF-8 text when it is text.
                    self.deliver(["type": "message", "id": id, "data": String(decoding: data, as: UTF8.self)])
                @unknown default:
                    break
                }
            }
        }
    }

    private func finishSocket(id: String, code: Int, reason: String) {
        guard let socket = sockets.removeValue(forKey: id) else { return }
        socketIDs[socket.task.taskIdentifier] = nil
        socket.receiver?.cancel()
        guard !socket.closed else { return }
        socket.closed = true
        deliver(["type": "close", "id": id, "code": code, "reason": reason])
    }

    // MARK: - HTTP

    private nonisolated static let methods: Set<String> = ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"]
    private nonisolated static let droppedRequestHeaders: Set<String> = [
        "authorization", "cookie", "host", "origin", "connection", "content-length", "transfer-encoding",
        "proxy-authorization", "dpop", "upgrade", "te", "keep-alive",
    ]
    private nonisolated static let droppedResponseHeaders: Set<String> = ["set-cookie", "set-cookie2", "www-authenticate"]

    private func http(id: String, body: [String: Any]) {
        guard requests[id] == nil else { return httpError(id: id, status: 409) }
        guard requests.count < limits.requests else { return httpError(id: id, status: 429) }
        guard let method = (body["method"] as? String)?.uppercased(), Self.methods.contains(method),
              let path = body["path"] as? String else { return httpError(id: id, status: 400) }
        var headers: [String: String] = [:]
        for (key, value) in body["headers"] as? [String: Any] ?? [:] {
            guard let value = value as? String, !Self.droppedRequestHeaders.contains(key.lowercased()),
                  headers.count < 64, key.utf8.count <= 256, value.utf8.count <= 8192 else { continue }
            headers[key] = value
        }
        var payload: Data?
        if let text = body["body"] as? String {
            guard text.utf8.count <= limits.requestBody * 4 / 3 + 4 else { return httpError(id: id, status: 413) }
            payload = (body["bodyEncoding"] as? String) == "base64" ? Data(base64Encoded: text) : Data(text.utf8)
            guard let payload else { return httpError(id: id, status: 400) }
            guard payload.count <= limits.requestBody else { return httpError(id: id, status: 413) }
        }
        guard let session else { return httpError(id: id, status: 503) }
        let source = source, limit = limits.responseBody, requestHeaders = headers, requestBody = payload
        // task-owner: kept in `requests` and cancelled by uninstall()
        requests[id] = Task { [weak self] in
            let answer = await Self.perform(method: method, path: path, headers: requestHeaders, body: requestBody,
                                            source: source, session: session, responseLimit: limit)
            guard let self, self.requests.removeValue(forKey: id) != nil else { return }
            self.deliver(answer.message(id: id))
        }
    }

    /// Makes the request with the bearer, once more with a new bearer after a 401, and answers the
    /// page's `http` message fields.
    @concurrent private nonisolated static func perform(
        method: String, path: String, headers: [String: String], body: Data?,
        source: any EngineConnectionSource, session: URLSession, responseLimit: Int
    ) async -> HTTPAnswer {
        do {
            let endpoint = try await source.ready()
            guard let url = engineURL(path: path, base: endpoint.httpBase) else { return HTTPAnswer(status: 400) }
            var refresh = false
            for _ in 0..<2 {
                var request = URLRequest(url: url)
                request.httpMethod = method
                for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
                let bearer = try await source.bearer(refresh: refresh)
                request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
                request.httpBody = body
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { return HTTPAnswer(status: 502) }
                if http.statusCode == 401, !refresh {
                    refresh = true
                    continue
                }
                guard data.count <= responseLimit else { return HTTPAnswer(status: 502) }
                return HTTPAnswer(data: data, response: http)
            }
            return HTTPAnswer(status: 401)
        } catch is CancellationError {
            return HTTPAnswer(status: 499)
        } catch {
            return HTTPAnswer(status: 502)
        }
    }

    /// The engine's answer to one page request, as the page's `http` message carries it.
    nonisolated struct HTTPAnswer: Sendable {
        var status: Int
        var headers: [String: String] = [:]
        var body: String?
        var base64 = false

        init(status: Int) {
            self.status = status
        }

        /// `data` as text when the content type is text and it decodes as UTF-8, else base64.
        init(data: Data, response: HTTPURLResponse) {
            status = response.statusCode
            for (key, value) in response.allHeaderFields {
                guard let key = key as? String, let value = value as? String,
                      !EngineBridge.droppedResponseHeaders.contains(key.lowercased()) else { continue }
                headers[key.lowercased()] = value
            }
            guard !data.isEmpty else { return }
            let type = headers["content-type"]?.lowercased() ?? ""
            let textual = type.hasPrefix("text/") || type.contains("json") || type.contains("javascript")
                || type.contains("xml") || type.contains("x-www-form-urlencoded")
            if textual, let text = String(data: data, encoding: .utf8) {
                body = text
            } else {
                body = data.base64EncodedString()
                base64 = true
            }
        }

        func message(id: String) -> [String: Any] {
            var message: [String: Any] = ["type": "http", "id": id, "status": status, "headers": headers]
            if let body { message["body"] = body }
            if base64 { message["bodyEncoding"] = "base64" }
            return message
        }
    }

    // MARK: - Host to page

    private func fail(id: String, _ why: String, close: Bool = false) {
        deliver(["type": "error", "id": id, "message": why])
        if close {
            if let socket = sockets[id] { socket.task.cancel(with: .goingAway, reason: nil) }
            finishSocketOrAnnounce(id: id)
        }
    }

    private func finishSocketOrAnnounce(id: String) {
        if sockets[id] != nil {
            finishSocket(id: id, code: 1006, reason: "")
        } else {
            deliver(["type": "close", "id": id, "code": 1006, "reason": ""])
        }
    }

    private func httpError(id: String, status: Int) {
        deliver(["type": "http", "id": id, "status": status, "headers": [String: String]()])
    }

    /// Hands `message` to the page. Calls go out in order on the main actor, so the page gets each
    /// socket's messages in the order they came.
    // MARK: - The pane's own link (cmux/hostLink.ts)

    /// The page showed a route (`location`, after each one): the pane records the chat it shows.
    public var onLocation: ((EnginePageLocation) -> Void)?

    /// Shows thread `id` of this computer's engine in the open page (`__cmuxEngineHost.openThread`).
    /// True once the page acked it (the route resolved); false when it refused the id, has no link,
    /// or is gone. Sent once: the page's first location is its URL, never this command.
    public func openThread(_ id: String) async -> Bool {
        await callHost("openThread", id)
    }

    /// Shows one of the engine client's own pages in the open page (`__cmuxEngineHost.navigate`), a
    /// path on its origin such as `/usage` or `/settings/providers`. True once the page acked it.
    public func navigate(_ path: String) async -> Bool {
        await callHost("navigate", path)
    }

    private func callHost(_ method: String, _ argument: String) async -> Bool {
        guard let webView else { return false }
        return await withCheckedContinuation { (answered: CheckedContinuation<Bool, Never>) in
            // The page's answer is its ack: a promise of true once the route resolved.
            webView.callAsyncJavaScript("return (await window.__cmuxEngineHost?.[f]?.(a)) === true",
                                        arguments: ["f": method, "a": argument], in: nil, in: .page) { result in
                switch result {
                case .success(let value):
                    answered.resume(returning: (value as? Bool) == true)
                case .failure(let error):
                    logger.debug("engine page call \(method, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                    answered.resume(returning: false)
                }
            }
        }
    }

    func deliver(_ message: [String: Any]) {
        guard let webView else { return }
        webView.callAsyncJavaScript("window.__cmuxEngineBridge?.receive(m)", arguments: ["m": message],
                                    in: nil, in: .page) { result in
            if case .failure(let error) = result {
                logger.debug("engine bridge delivery failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private static func sessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.connectionProxyDictionary = [:]
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 16
        return configuration
    }
}

/// The bridge session's delegate: reports WebSocket opens, closes and failures by task id, and
/// never follows a redirect (the engine is the only server the page may reach).
nonisolated final class EngineSocketEvents: NSObject, URLSessionWebSocketDelegate, Sendable {
    struct Event: Sendable {
        enum Kind: Sendable {
            case opened
            case closed(code: Int, reason: String)
            /// The task ended; `status` is the HTTP status of a refused upgrade.
            case completed(status: Int?)
        }

        let taskIdentifier: Int
        let kind: Kind
    }

    private let sink: @Sendable (Event) -> Void

    init(sink: @escaping @Sendable (Event) -> Void) {
        self.sink = sink
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        sink(Event(taskIdentifier: webSocketTask.taskIdentifier, kind: .opened))
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        let text = reason.map { String(decoding: $0, as: UTF8.self) } ?? ""
        sink(Event(taskIdentifier: webSocketTask.taskIdentifier, kind: .closed(code: closeCode.rawValue, reason: text)))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard task is URLSessionWebSocketTask else { return }
        let status = (task.response as? HTTPURLResponse)?.statusCode
        sink(Event(taskIdentifier: task.taskIdentifier, kind: .completed(status: status)))
    }

    // The completion-handler form, not `async -> URLRequest?`: the async form's Objective-C thunk
    // crashes the Swift 6.3 cross-compiler (signal 11 in emitNativeToForeignThunk).
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Where the engine page is (its `location` message): its path, and the thread it shows when that
/// is a thread of this computer's engine.
public nonisolated struct EnginePageLocation: Sendable, Equatable {
    public var path: String
    /// A thread of this computer's engine; nil for a draft, a page, or another machine's thread.
    public var threadId: String?
    /// The first location of a page load: the page just booted (on its index unless told otherwise).
    public var boot: Bool

    public init(path: String, threadId: String?, boot: Bool = false) {
        self.path = path
        self.threadId = threadId
        self.boot = boot
    }

    init(_ body: [String: Any]) {
        path = String((body["path"] as? String ?? "").prefix(2048))
        let thread = body["threadId"] as? String
        threadId = thread.flatMap { (1...200).contains($0.utf8.count) ? $0 : nil }
        boot = body["boot"] as? Bool ?? false
    }
}
