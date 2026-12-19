#if DEBUG && canImport(ObjectiveC)
import CmuxEgress
import CmuxNextControl
import Foundation
import os

/// Debug Settings > Dev Knobs > Network in a DEV build: offline, added latency and jitter, dropped
/// requests and a line per request (`log.network`), for the app's own HTTP requests.
///
/// It reaches every URLSession the app makes through ``CmuxEgress/session(site:configuration:delegate:delegateQueue:)``
/// and ``CmuxEgress/shared(site:)`` (the egress gate's rule: every session is made there), as a protocol
/// class after the gate (``CmuxEgress/setDebugShaper(_:protocolClassName:)``), registered once at launch. It does
/// not reach WKWebView and Chromium pages (their own network stacks), URLSession WebSocket tasks (no
/// URLProtocol sees them), NWConnection, the terminal daemon's or acpmux's traffic (other processes), or
/// a session made before launch registered it.
///
/// URLSession makes the protocol objects itself, so they find their ``DevNetworkShaper`` where the gate keeps
/// it (``CmuxEgress/debugShaper``). While no knob is set, ``canInit(with:)`` answers false after one lock read,
/// so a request takes the system's path untouched. A claimed request waits its delay on its own loading
/// thread's run loop, then fails or goes out again on the shaper's forwarding session (the default
/// configuration: shared cookies and cache), marked so this class lets it through; its response, data,
/// redirects and end come back to the original task.
nonisolated final class DevNetworkProtocol: URLProtocol {
    /// The request marker of the forwarded copy.
    static let handledKey = "cmux.devKnobs.network"

    private struct Load {
        var stopped = false
        var task: URLSessionDataTask?
        var redirected = false
        var started = ContinuousClock.now
        var delayMs = 0
    }

    private enum Pending {
        case drop, pass
    }

    /// Read and written from the loading thread and the forwarding session's delegate queue.
    private let load = OSAllocatedUnfairLock(initialState: Load())
    /// The delayed step: set, read and cleared on the loading thread only (``startLoading()``, ``fire()``, ``stopLoading()``).
    private var pending: (step: Pending, delayMs: Int)?

    private static var shaper: DevNetworkShaper? { CmuxEgress.debugShaper as? DevNetworkShaper }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let scheme = request.url?.scheme?.lowercased(), scheme == "http" || scheme == "https",
              property(forKey: handledKey, in: request) == nil else { return false }
        return shaper?.shape.isActive == true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        load.withLock { $0.started = .now }
        guard let shaper = Self.shaper else { return fail(URLError(.unknown), delayMs: 0) }
        var random = SystemRandomNumberGenerator()
        switch shaper.shape.decide(using: &random) {
        case .offline:
            fail(URLError(.notConnectedToInternet), delayMs: 0)
        case .drop(let delayMs):
            later(.drop, delayMs)
        case .pass(let delayMs):
            later(.pass, delayMs)
        }
    }

    override func stopLoading() {
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(fire), object: nil)
        pending = nil
        let task = load.withLock { state -> URLSessionDataTask? in
            state.stopped = true
            return state.task
        }
        task?.cancel()
    }

    /// Runs `step` after `delayMs` on this loading thread's run loop (in the mode it loads in), where URLSession
    /// expects the protocol's calls, so nothing crosses threads to wait.
    private func later(_ step: Pending, _ delayMs: Int) {
        pending = (step, delayMs)
        guard delayMs > 0 else { return fire() }
        let mode = RunLoop.current.currentMode ?? .default
        perform(#selector(fire), with: nil, afterDelay: Double(delayMs) / 1_000, inModes: [mode])
    }

    @objc private func fire() {
        guard let pending, !load.withLock({ $0.stopped }) else { return }
        self.pending = nil
        switch pending.step {
        case .drop:
            fail(URLError(.networkConnectionLost), delayMs: pending.delayMs)
        case .pass:
            forward(delayMs: pending.delayMs)
        }
    }

    private func fail(_ error: URLError, delayMs: Int) {
        log(status: "error \(error.code.rawValue)", delayMs: delayMs)
        client?.urlProtocol(self, didFailWithError: error)
    }

    private func forward(delayMs: Int) {
        guard let shaper = Self.shaper, let copy = (request as NSURLRequest).mutableCopy() as? NSMutableURLRequest else {
            return fail(URLError(.unknown), delayMs: delayMs)
        }
        URLProtocol.setProperty(true, forKey: Self.handledKey, in: copy)
        load.withLock { $0.delayMs = delayMs }
        let task = shaper.start(copy as URLRequest, for: self)
        let stopped = load.withLock { state -> Bool in
            state.task = task
            return state.stopped
        }
        if stopped { task.cancel() }
    }

    // MARK: Forwarded events

    func forwarded(response: URLResponse) {
        guard !load.withLock({ $0.redirected }) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    }

    func forwarded(data: Data) {
        guard !load.withLock({ $0.redirected }) else { return }
        client?.urlProtocol(self, didLoad: data)
    }

    func forwarded(redirect request: URLRequest, response: HTTPURLResponse) {
        load.withLock { $0.redirected = true }
        log(status: "\(response.statusCode) redirect", delayMs: load.withLock { $0.delayMs })
        client?.urlProtocol(self, wasRedirectedTo: request, redirectResponse: response)
    }

    func forwarded(end error: (any Error)?, response: URLResponse?) {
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
        guard let shaper = Self.shaper, let level = shaper.shape.logLevel else { return }
        let elapsed = ContinuousClock.now - load.withLock { $0.started }
        let ms = Int(elapsed.components.seconds * 1_000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
        let method = request.httpMethod ?? "GET"
        let host = request.url?.host ?? "?"
        let path = request.url?.path ?? ""
        if level == "info" {
            shaper.logger.info("\(method, privacy: .public) \(host, privacy: .public)\(path, privacy: .private) \(status, privacy: .public) \(ms, privacy: .public) ms (+\(delayMs, privacy: .public) ms)")
        } else {
            shaper.logger.debug("\(method, privacy: .public) \(host, privacy: .public)\(path, privacy: .private) \(status, privacy: .public) \(ms, privacy: .public) ms (+\(delayMs, privacy: .public) ms)")
        }
    }
}

/// The dev knobs' network shape and the one session the claimed requests go out again on, with the delegate
/// that hands each task's events back to its ``DevNetworkProtocol``. One per ``DevKnobsService``, which hands it
/// to the egress gate at launch.
nonisolated final class DevNetworkShaper: NSObject, URLSessionDataDelegate, Sendable {
    let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "dev-knobs.network")
    private let shapeLock = OSAllocatedUnfairLock(initialState: DevNetworkShape())
    /// The forwarded requests by task id. A URLProtocol is not Sendable, so the lock holds them as unchecked
    /// state: they are read and written only under the lock, and each is used after by its URLProtocol client
    /// calls, which take any thread.
    private let owners = OSAllocatedUnfairLock<[Int: DevNetworkProtocol]>(uncheckedState: [:])
    private let sessionLock = OSAllocatedUnfairLock<URLSession?>(initialState: nil)

    /// The plan's `network`, read by every request the protocol sees.
    var shape: DevNetworkShape {
        get { shapeLock.withLock { $0 } }
        set { shapeLock.withLock { $0 = newValue } }
    }

    private func session() -> URLSession {
        sessionLock.withLock { session in
            if let session { return session }
            // Through the gate like every session: the marker keeps DevNetworkProtocol out of its own copies.
            let made = CmuxEgress.session(site: "CmuxNextDebugSettings.DevNetworkShaper", configuration: .default, delegate: self)
            session = made
            return made
        }
    }

    func start(_ request: URLRequest, for owner: DevNetworkProtocol) -> URLSessionDataTask {
        let task = session().dataTask(with: request)
        owners.withLockUnchecked { $0[task.taskIdentifier] = owner }
        task.resume()
        return task
    }

    private func owner(_ task: URLSessionTask) -> DevNetworkProtocol? {
        owners.withLockUnchecked { $0[task.taskIdentifier] }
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
        let owner = owners.withLockUnchecked { $0.removeValue(forKey: task.taskIdentifier) }
        owner?.forwarded(end: error, response: task.response)
    }
}
#endif
