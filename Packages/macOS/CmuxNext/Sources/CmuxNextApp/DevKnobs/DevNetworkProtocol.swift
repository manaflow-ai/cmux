#if DEBUG
import CmuxEgress
import CmuxNextControl
import Foundation
import os

/// Debug Settings > Dev Knobs > Network in a DEV build: offline, added latency and jitter, dropped
/// requests and a line per request (`log.network`), for the app's own HTTP requests.
///
/// It reaches every URLSession the app makes through ``CmuxEgress/session(site:configuration:delegate:delegateQueue:)``
/// and ``CmuxEgress/shared(site:)`` (the egress gate's rule: every session is made there), as a protocol
/// class after the gate (``CmuxEgress/setDebugProtocolClasses(_:)``), registered once at launch. It does
/// not reach WKWebView and Chromium pages (their own network stacks), URLSession WebSocket tasks (no
/// URLProtocol sees them), NWConnection, the terminal daemon's or acpmux's traffic (other processes), or
/// a session made before launch registered it.
///
/// While no knob is set, ``canInit(with:)`` answers false after one lock read, so a request takes the
/// system's path untouched. A claimed request waits its delay, then fails or goes out again on one
/// forwarding session (the default configuration: shared cookies and cache) marked so this class lets
/// it through, and its response, data, redirects and end come back to the original task.
nonisolated final class DevNetworkProtocol: URLProtocol, @unchecked Sendable {
    private static let shapeLock = OSAllocatedUnfairLock(initialState: DevNetworkShape())
    /// The request marker of the forwarded copy.
    static let handledKey = "cmux.devKnobs.network"
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "dev-knobs.network")
    private static let forwarder = DevNetworkForwarder()

    /// What the network knobs do now (``DevKnobsService`` sets it from the plan's `network`).
    static var shape: DevNetworkShape {
        get { shapeLock.withLock { $0 } }
        set { shapeLock.withLock { $0 = newValue } }
    }

    /// Puts this class into every gated session made from now on. Once, at launch.
    static func install() {
        CmuxEgress.setDebugProtocolClasses([DevNetworkProtocol.self])
    }

    private struct Load {
        var stopped = false
        var task: URLSessionDataTask?
        var redirected = false
        var started = ContinuousClock.now
        var delayMs = 0
    }

    private let load = OSAllocatedUnfairLock(initialState: Load())

    override class func canInit(with request: URLRequest) -> Bool {
        guard let scheme = request.url?.scheme?.lowercased(), scheme == "http" || scheme == "https",
              property(forKey: handledKey, in: request) == nil else { return false }
        return shape.isActive
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        load.withLock { $0.started = .now }
        var random = SystemRandomNumberGenerator()
        let decision = Self.shape.decide(using: &random)
        switch decision {
        case .offline:
            fail(URLError(.notConnectedToInternet), delayMs: 0)
        case .drop(let delayMs):
            after(delayMs) { $0.fail(URLError(.networkConnectionLost), delayMs: delayMs) }
        case .pass(let delayMs):
            after(delayMs) { $0.forward(delayMs: delayMs) }
        }
    }

    override func stopLoading() {
        let task = load.withLock { state -> URLSessionDataTask? in
            state.stopped = true
            return state.task
        }
        task?.cancel()
    }

    private func after(_ delayMs: Int, _ body: @escaping @Sendable (DevNetworkProtocol) -> Void) {
        guard delayMs > 0 else { return body(self) }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(delayMs)) { [self] in
            guard !load.withLock({ $0.stopped }) else { return }
            body(self)
        }
    }

    private func fail(_ error: URLError, delayMs: Int) {
        log(status: "error \(error.code.rawValue)", delayMs: delayMs)
        client?.urlProtocol(self, didFailWithError: error)
    }

    private func forward(delayMs: Int) {
        guard let copy = (request as NSURLRequest).mutableCopy() as? NSMutableURLRequest else {
            return fail(URLError(.unknown), delayMs: delayMs)
        }
        URLProtocol.setProperty(true, forKey: Self.handledKey, in: copy)
        load.withLock { $0.delayMs = delayMs }
        let task = Self.forwarder.start(copy as URLRequest, for: self)
        let stopped = load.withLock { state -> Bool in
            state.task = task
            return state.stopped
        }
        if stopped { task.cancel() }
    }

    // MARK: Forwarded events

    fileprivate func forwarded(response: URLResponse) {
        guard !load.withLock({ $0.redirected }) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    }

    fileprivate func forwarded(data: Data) {
        guard !load.withLock({ $0.redirected }) else { return }
        client?.urlProtocol(self, didLoad: data)
    }

    fileprivate func forwarded(redirect request: URLRequest, response: HTTPURLResponse) {
        load.withLock { $0.redirected = true }
        log(status: "\(response.statusCode) redirect", delayMs: load.withLock { $0.delayMs })
        client?.urlProtocol(self, wasRedirectedTo: request, redirectResponse: response)
    }

    fileprivate func forwarded(end error: (any Error)?, response: URLResponse?) {
        guard !load.withLock({ $0.redirected }) else { return }
        let delayMs = load.withLock { $0.delayMs }
        if let error {
            log(status: "error \((error as? URLError)?.code.rawValue ?? -1)", delayMs: delayMs)
            client?.urlProtocol(self, didFailWithError: error)
        } else {
            log(status: (response as? HTTPURLResponse).map { String($0.statusCode) } ?? "done", delayMs: delayMs)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    /// `log.network`: one line per request, its result, its time and the delay the knobs added.
    private func log(status: String, delayMs: Int) {
        guard let level = Self.shape.logLevel else { return }
        let elapsed = ContinuousClock.now - load.withLock { $0.started }
        let ms = Int(elapsed.components.seconds * 1_000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
        let method = request.httpMethod ?? "GET"
        let host = request.url?.host ?? "?"
        let path = request.url?.path ?? ""
        if level == "info" {
            Self.logger.info("\(method, privacy: .public) \(host, privacy: .public)\(path, privacy: .private) \(status, privacy: .public) \(ms, privacy: .public) ms (+\(delayMs, privacy: .public) ms)")
        } else {
            Self.logger.debug("\(method, privacy: .public) \(host, privacy: .public)\(path, privacy: .private) \(status, privacy: .public) \(ms, privacy: .public) ms (+\(delayMs, privacy: .public) ms)")
        }
    }
}

/// The one session the claimed requests go out again on, and the delegate that hands each task's events
/// back to its ``DevNetworkProtocol``.
private nonisolated final class DevNetworkForwarder: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let owners = OSAllocatedUnfairLock<[Int: DevNetworkProtocol]>(initialState: [:])
    private let sessionLock = OSAllocatedUnfairLock<URLSession?>(uncheckedState: nil)

    private func session() -> URLSession {
        sessionLock.withLockUnchecked { session in
            if let session { return session }
            // Through the gate like every session: the marker keeps DevNetworkProtocol out of its own copies.
            let made = CmuxEgress.session(site: "CmuxNextApp.DevNetworkProtocol", configuration: .default, delegate: self)
            session = made
            return made
        }
    }

    func start(_ request: URLRequest, for owner: DevNetworkProtocol) -> URLSessionDataTask {
        let task = session().dataTask(with: request)
        owners.withLock { $0[task.taskIdentifier] = owner }
        task.resume()
        return task
    }

    private func owner(_ task: URLSessionTask) -> DevNetworkProtocol? {
        owners.withLock { $0[task.taskIdentifier] }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        owner(dataTask)?.forwarded(response: response)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        owner(dataTask)?.forwarded(data: data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        // The original task follows the redirect itself (through every protocol class again).
        owner(task)?.forwarded(redirect: request, response: response)
        completionHandler(nil)
        task.cancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(.performDefaultHandling, nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let owner = owners.withLock { $0.removeValue(forKey: task.taskIdentifier) }
        owner?.forwarded(end: error, response: task.response)
    }
}
#endif
