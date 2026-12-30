import CmuxNextWakeups
import Foundation

/// A DevTools method sent to Chromium (``CEFRuntime/sendDevTools(_:method:encodedParams:)``).
struct CEFDevToolsSend {
    /// The message whose result the caller awaits.
    let key: CEFDevToolsKey
    /// The result when Chromium answered inside the call, before any waiter existed.
    let answered: Result<String, any Error>?
}

/// A DevTools call's parameters: JSON text made in the caller's turn, or values to encode off the main actor.
private enum CEFDevToolsParams {
    case encoded(String)
    case large([String: any Sendable])
}

extension CEFRuntime {
    /// Longest wait for an in-process DevTools result.
    static let devToolsTimeout: Duration = .seconds(5)

    /// Runs a DevTools method in process and returns its JSON result, or throws `timedOut` when no result arrives
    /// within `timeout`. For cmux's own small parameters (a few values, a document script): they are encoded in the
    /// caller's turn. Parameters a page or an agent can make large go through ``devTools(_:method:payload:timeout:)``.
    func devTools(_ browser: Int32, method: String, params: [String: Any] = [:],
                  timeout: Duration = CEFRuntime.devToolsTimeout) async throws -> String {
        try await devTools(browser, method: method, .encoded(CEFDevToolsResult.params(params)), timeout: timeout)
    }

    /// Runs a DevTools method whose parameters may be megabytes (an app page's script batch, an agent's script):
    /// large ones (``CEFDevToolsResult/isLarge(_:)``) are encoded off the main actor, and the call still reaches
    /// Chromium in its browser's call order (``CEFDevToolsCallOrder``).
    func devTools(_ browser: Int32, method: String, payload: [String: any Sendable],
                  timeout: Duration = CEFRuntime.devToolsTimeout) async throws -> String {
        let params: CEFDevToolsParams = CEFDevToolsResult.isLarge(payload) ? .large(payload) : .encoded(CEFDevToolsResult.params(payload))
        return try await devTools(browser, method: method, params, timeout: timeout)
    }

    private func devTools(_ browser: Int32, method: String, _ params: CEFDevToolsParams, timeout: Duration) async throws -> String {
        guard shim != nil else { throw BrowserTabError.closed }
        let sent: CEFDevToolsSend?
        if case .encoded(let text) = params, devToolsOrder.isIdle(browser) {
            // Nothing of this browser waits: sent in this turn, as an op the caller makes next expects.
            sent = sendDevTools(browser, method: method, encodedParams: text)
        } else {
            let ticket = devToolsOrder.take(browser)
            let text: String
            switch params {
            case .encoded(let encoded): text = encoded
            case .large(let values): text = await CEFDevToolsResult.encodedParams(values)
            }
            await devToolsOrder.turn(ticket, of: browser)
            sent = sendDevTools(browser, method: method, encodedParams: text)
            devToolsOrder.leave(ticket, of: browser)
        }
        // The shim can return to the caller before the task reaches `result`.
        // Keep a marker across that turn so a callback that arrives immediately
        // after `devToolsCall` is retained instead of being mistaken for a
        // synchronous answer after `sendDevTools` has restored its table.
        if let sent, sent.answered == nil { unawaitedDevTools[sent.key] = .some(nil) }
        return try await awaitedResult(of: sent, method: method, timeout: timeout)
    }

    /// Calls `declaration` with `texts` as its one array argument in `browser`'s main frame, as a process message to
    /// its renderer (`cmux_shim_page_call`), in the browser's call order. The texts go as bytes: Chromium parses no
    /// DevTools envelope on the main thread for them, as `Runtime.callFunctionOn` made it do (RFD 0226).
    ///
    /// - Returns: False when the shim has no page calls or the browser or its main frame is gone (the caller sends
    ///   it over DevTools instead). Throws `timedOut` when the renderer does not answer within `timeout`, and a
    ///   JavaScript error when it could not run the function.
    func pageCall(_ browser: Int32, declaration: String, texts: [String], timeout: Duration = CEFRuntime.devToolsTimeout) async throws -> Bool {
        guard let shim, let pageCall = shim.pageCall else { return false }
        let packed = Self.packedPageCallTexts(texts)
        let send = { () -> Int32 in
            packed.withUnsafeBytes { bytes in declaration.withCString { pageCall(browser, $0, bytes.baseAddress, bytes.count) } }
        }
        let id: Int32
        if devToolsOrder.isIdle(browser) {
            id = send()
        } else {
            let ticket = devToolsOrder.take(browser)
            await devToolsOrder.turn(ticket, of: browser)
            id = send()
            devToolsOrder.leave(ticket, of: browser)
        }
        guard id != 0 else { return false }
        _ = try await result(of: CEFDevToolsSend(key: CEFDevToolsKey(browser: browser, message: id), answered: nil),
                             method: "page call", timeout: timeout)
        return true
    }

    /// `texts` as `cmux_shim_page_call` takes them: each a 32-bit little-endian byte length, then its UTF-8 bytes.
    nonisolated static func packedPageCallTexts(_ texts: [String]) -> Data {
        var data = Data(capacity: texts.reduce(0) { $0 + 4 + $1.utf8.count })
        for text in texts {
            withUnsafeBytes(of: UInt32(text.utf8.count).littleEndian) { data.append(contentsOf: $0) }
            data.append(contentsOf: text.utf8)
        }
        return data
    }

    /// Sends a DevTools method in the caller's turn when no call of `browser` waits, else at its turn in the
    /// browser's call order; either way only while `allowed()` still holds at the send (a page picture: its page
    /// still lives and quit did not begin). For cmux's own small parameters (encoded in the caller's turn).
    ///
    /// - Parameter sentNow: Called in the caller's turn when the call was sent then, with false when Chromium
    ///   refused it (the page is gone); never called for a call that waits its turn.
    /// - Returns: Awaits the JSON result. Throws `snapshotUnavailable` when `allowed()` was false at the send,
    ///   `closed` when the browser was gone, closes or quit begins first, and `timedOut` after `timeout`.
    func startDevTools(_ browser: Int32, method: String, params: [String: Any], timeout: Duration = CEFRuntime.devToolsTimeout,
                       sentNow: ((Bool) -> Void)? = nil,
                       while allowed: @escaping @MainActor @Sendable () -> Bool) -> @MainActor @Sendable () async throws -> String {
        let text = CEFDevToolsResult.params(params)
        if devToolsOrder.isIdle(browser) {
            guard allowed() else { return { throw BrowserTabError.snapshotUnavailable } }
            let sent = sendDevTools(browser, method: method, encodedParams: text)
            sentNow?(sent != nil)
            // The caller awaits from a later turn: an answer that comes first is kept for it.
            if let sent, sent.answered == nil { unawaitedDevTools[sent.key] = .some(nil) }
            return { [weak self] in
                guard let self else { throw BrowserTabError.closed }
                return try await self.awaitedResult(of: sent, method: method, timeout: timeout)
            }
        }
        let ticket = devToolsOrder.take(browser)
        // task-owner: awaited by the returned closure; it always leaves its ticket, so later calls of the browser go.
        let call = Task { @MainActor [weak self] () throws -> String in
            guard let self else { throw BrowserTabError.closed }
            await self.devToolsOrder.turn(ticket, of: browser)
            let mayGo = allowed()
            let sent = mayGo ? self.sendDevTools(browser, method: method, encodedParams: text) : nil
            self.devToolsOrder.leave(ticket, of: browser)
            guard mayGo else { throw BrowserTabError.snapshotUnavailable }
            return try await self.result(of: sent, method: method, timeout: timeout)
        }
        return { try await call.value }
    }

    /// ``startDevTools(_:method:params:timeout:sentNow:while:)`` for parameters that may be large (a page's document scripts):
    /// small ones go as there; a large one takes its place in the browser's call order in the caller's turn and is
    /// encoded off the main actor, as ``devTools(_:method:payload:timeout:)`` does. Calls started one after another in
    /// one turn reach Chromium in that order, and their answers can be awaited together, in about one round trip.
    func startDevTools(_ browser: Int32, method: String, payload: [String: any Sendable],
                       timeout: Duration = CEFRuntime.devToolsTimeout) -> @MainActor @Sendable () async throws -> String {
        guard CEFDevToolsResult.isLarge(payload) else {
            return startDevTools(browser, method: method, params: payload, timeout: timeout) { true }
        }
        let ticket = devToolsOrder.take(browser)
        // task-owner: awaited by the returned closure; it always leaves its ticket, so later calls of the browser go.
        // main-hop-allow: the browser's DevTools call order (the ticket taken above, in the caller's turn); the hop does one send once the large parameters are encoded off main, as devTools(_:method:payload:timeout:) does
        let call = Task { @MainActor [weak self] () throws -> String in
            let text = await CEFDevToolsResult.encodedParams(payload)
            guard let self else { throw BrowserTabError.closed }
            await self.devToolsOrder.turn(ticket, of: browser)
            let sent = self.sendDevTools(browser, method: method, encodedParams: text)
            self.devToolsOrder.leave(ticket, of: browser)
            return try await self.result(of: sent, method: method, timeout: timeout)
        }
        return { try await call.value }
    }

    /// ``result(of:method:timeout:)`` of a call ``startDevTools(_:method:params:timeout:sentNow:while:)`` sent in an earlier
    /// turn: its answer if it came meanwhile, `closed` when its browser closed or quit began meanwhile.
    private func awaitedResult(of sent: CEFDevToolsSend?, method: String, timeout: Duration) async throws -> String {
        guard let sent, sent.answered == nil else { return try await result(of: sent, method: method, timeout: timeout) }
        guard let entry = unawaitedDevTools.removeValue(forKey: sent.key) else { throw BrowserTabError.closed }
        if let answered = entry { return try answered.get() }
        return try await result(of: sent, method: method, timeout: timeout)
    }

    /// The JSON result of a DevTools method ``sendDevTools(_:method:encodedParams:)`` sent (nil: the browser was
    /// gone): the answer Chromium gave inside the call, else the one it gives later. Throws `timedOut` when none
    /// comes within `timeout`, and `closed` when the browser closes or quit begins first (its late answer is then
    /// dropped).
    private func result(of sent: CEFDevToolsSend?, method: String, timeout: Duration) async throws -> String {
        guard let sent else { throw BrowserTabError.closed }
        if let answered = sent.answered { return try answered.get() }
        return try await devToolsCalls.reply(for: sent.key, timeout: timeout) {
            BrowserTabError.timedOut("DevTools \(method) (\(timeout))")
        }
    }

    /// A one-way DevTools method (a freeze) in `browser`'s call order: sent now when no call of `browser` waits,
    /// else right after the last one; nobody waits for its result. For a few scalar parameters only: they are
    /// encoded in the caller's turn.
    ///
    /// - Returns: False when it was sent now and Chromium refused it (the page is gone); true when it was sent,
    ///   or waits its turn.
    @discardableResult
    func postDevTools(_ browser: Int32, method: String, params: [String: Any]) -> Bool {
        let text = CEFDevToolsResult.params(params)
        return devToolsOrder.post(browser) { [weak self] in
            self?.sendDevTools(browser, method: method, encodedParams: text) != nil
        }
    }

    /// Sends a DevTools method whose parameters are JSON text, now, in this turn: only from the paths above, so
    /// every call keeps its browser's order. Nil when the browser is gone.
    private func sendDevTools(_ browser: Int32, method: String, encodedParams: String) -> CEFDevToolsSend? {
        guard let shim else { return nil }
        // Input sent to the page, or a script run with a gesture, may give it user activation (`CEFTab+UserClose`).
        if method.hasPrefix("Input.") || encodedParams.contains("\"userGesture\":true") {
            tabsByBrowser[browser]?.mayHaveUserActivation = true
        }
        #if DEBUG || CMUX_BENCH_HOOKS
        WakeupLedger.shared.record("CEF.call", reason: CEFDevToolsLedger.reason(method: method, encodedParams: encodedParams))
        #endif
        // Chromium answers some methods inside the shim call (SendDevToolsMessage), before a
        // waiter exists; without this the result was dropped and the call
        // timed out after `timeout` (every device emulation lost 5 s on
        // Emulation.setEmitTouchEventsForMouse).
        // A nested run loop inside the call may start another call: keep the outer one's table.
        let outer = synchronousDevToolsResults
        synchronousDevToolsResults = [:]
        let start = ContinuousClock.now
        let message = shim.devToolsCall(browser, method, encodedParams)
        noteNativeSend(method: method, bytes: encodedParams.utf8.count, took: .now - start)
        let answered = synchronousDevToolsResults
        synchronousDevToolsResults = outer.map { $0.merging(answered ?? [:]) { first, _ in first } }
        guard message != 0 else { return nil }
        let key = CEFDevToolsKey(browser: browser, message: message)
        return CEFDevToolsSend(key: key, answered: answered?[key])
    }

    /// Records a shim call that held the main thread past ``slowDevToolsSend``. No timeout can end it: Chromium
    /// dispatches every DevTools message on its UI thread, which is the main thread (CEF posts a send from any
    /// other thread back to it), and a method the browser process answers runs inside the call. The reply
    /// timeout only starts after it. One public log line names the method and its size, which a hang report's
    /// stack (`cmux_shim_devtools_call`) does not.
    private func noteNativeSend(method: String, bytes: Int, took: Duration) {
        guard took > Self.slowDevToolsSend else { return }
        if slowDevToolsSends.count == Self.slowDevToolsSendLimit { slowDevToolsSends.removeFirst() }
        slowDevToolsSends.append(CEFDevToolsSlowSend(method: method, paramsBytes: bytes, took: took))
        let ms = Double(took.components.seconds) * 1000 + Double(took.components.attoseconds) / 1e15
        logger.notice("devtools send held the main thread \(ms, format: .fixed(precision: 1), privacy: .public) ms: \(method, privacy: .public), \(bytes, privacy: .public) bytes of parameters")
    }

    /// The longest shim call a DevTools send may take before it is recorded: one 60 Hz frame.
    static let slowDevToolsSend: Duration = .milliseconds(16)
    /// The most slow sends ``slowDevToolsSends`` keeps.
    static let slowDevToolsSendLimit = 32
}

/// A DevTools send whose shim call held the main thread past ``CEFRuntime/slowDevToolsSend``.
struct CEFDevToolsSlowSend: Equatable {
    let method: String
    /// The parameters' JSON text, in UTF-8 bytes.
    let paramsBytes: Int
    /// The shim call, entry to return.
    let took: Duration
}
