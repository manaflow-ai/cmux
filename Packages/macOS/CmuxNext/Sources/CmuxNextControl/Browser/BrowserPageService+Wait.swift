public import CmuxNextSettings
import CmuxNextWakeups
import Foundation

/// `browser.page.wait` and `browser.page.screenshot`.
extension BrowserPageService {
    /// `timeout_ms` when the request names none (the old `cmux browser wait`).
    static let defaultWaitMilliseconds = 5_000
    static let maximumWaitMilliseconds = 120_000
    /// One page wait lasts at most this long, then starts again for the rest
    /// of the time: Chromium's DevTools calls end after 5 s, and a promise
    /// WebKit never settles (a navigation) cannot hold the wait.
    static let pageWaitChunkMilliseconds = 4_000
    /// A full-page capture scrolls and snapshots the page tile by tile.
    static let screenshotDeadline: Duration = .seconds(30)

    func waitAndCaptureMethods() -> [ControlMethod] {
        let engine = engine
        let allowsUnsafeCapture = allowsUnsafeCapture
        let allowsLoopbackCapture = allowsLoopbackCapture
        return [
            .async("browser.page.wait") { call in
                let tab = try Self.tab(call)
                let condition = try Self.waitCondition(call)
                let timeoutMs = try Self.waitTimeout(call)
                try await Self.waitUntil(engine, tab, condition, timeoutMs: timeoutMs, method: call.method)
                var result = Self.base(tab)
                result["waited"] = true
                return .object(result)
            }.withDeadline(.fixed(.milliseconds(Self.maximumWaitMilliseconds) + .seconds(3))),
            .async("browser.page.screenshot") { call in
                let tab = try Self.tab(call)
                let params = call.request.params
                let selector = params["selector"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
                let fullPage = params["full_page"]?.boolValue == true
                let capture: BrowserPageCapture
                var allowed = allowsUnsafeCapture
                if !allowed, allowsLoopbackCapture { allowed = try await Self.servesLoopbackPage(engine, tab) }
                // An agent sees the tabs of its own browser profile. The page hides password, one-time-code, card and
                // stored-key fields and unreadable frames while the shot is taken, and the shot is refused when that
                // cannot be checked. The person's tabs (their profile) refuse, whoever holds a lease on them.
                var masked = false
                if !allowed, tab.browserProfileID != nil, Self.isAgentProfile(tab.browserProfileID) { allowed = true; masked = true }
                switch (selector, fullPage) {
                case (.some, true):
                    throw ControlError.invalidParams(ControlStrings.text("control.error.screenshotSelectorOrFullPage",
                                                                         "browser.page.screenshot takes params.selector or params.full_page, not both"))
                case (.some(let selector), false):
                    guard allowed else { throw Self.unguardedCaptureRefusal() }
                    capture = .clip(try await Self.clip(engine, tab, selector))
                case (nil, true):
                    guard allowed else { throw Self.unguardedCaptureRefusal() }
                    capture = .fullPage
                case (nil, false):
                    guard allowed else { throw Self.unguardedCaptureRefusal() }
                    capture = .viewport
                }
                var token: String?
                if masked {
                    // Mask, mask again just before the pixels (a shadow root attached meanwhile), and drop the
                    // image if the document changed or the mask was lost while the shot ran.
                    let first = try await Self.run(engine, .evaluate(BrowserPageScripts.captureMask()), tab)["value"]
                    let again = first?["error"] == nil
                        ? try await Self.run(engine, .evaluate(BrowserPageScripts.captureMask(again: true)), tab)["value"] : first
                    token = first?["token"]?.stringValue
                    if let message = again?["error"]?.stringValue ?? (token == nil ? "no mask answer" : nil)
                        ?? (again?["token"]?.stringValue == token ? nil : "the page changed") {
                        _ = try? await Self.run(engine, .evaluate(BrowserPageScripts.captureUnmask), tab)
                        throw ControlError(code: "capture_unmasked", message: message)
                    }
                }
                let shot: JSONValue
                do { shot = try await Self.run(engine, .screenshot(capture), tab) } catch {
                    if masked { _ = try? await Self.run(engine, .evaluate(BrowserPageScripts.captureUnmask), tab) }
                    throw error
                }
                if masked {
                    let end = try? await Self.run(engine, .evaluate(BrowserPageScripts.captureUnmask), tab)["value"]?["token"]?.stringValue
                    if end != token { throw ControlError(code: "capture_unmasked", message: "Screenshot dropped: the page changed while it was taken") }
                }
                var result = Self.base(tab)
                result["waited"] = true
                return .object(result)
            }.withDeadline(.fixed(.milliseconds(Self.maximumWaitMilliseconds) + .seconds(3))),
            .async("browser.page.screenshot") { call in
                let tab = try Self.tab(call)
                let params = call.request.params
                let selector = params["selector"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
                let fullPage = params["full_page"]?.boolValue == true
                let capture: BrowserPageCapture
                var allowed = allowsUnsafeCapture
                if !allowed, allowsLoopbackCapture { allowed = try await Self.servesLoopbackPage(engine, tab) }
                // An agent sees the tabs of its own browser profile. The page hides password, one-time-code, card and
                // stored-key fields and unreadable frames while the shot is taken, and the shot is refused when that
                // cannot be checked. The person's tabs (their profile) refuse, whoever holds a lease on them.
                var masked = false
                if !allowed, tab.browserProfileID != nil, Self.isAgentProfile(tab.browserProfileID) { allowed = true; masked = true }
                switch (selector, fullPage) {
                case (.some, true):
                    throw ControlError.invalidParams(ControlStrings.text("control.error.screenshotSelectorOrFullPage",
                                                                         "browser.page.screenshot takes params.selector or params.full_page, not both"))
                case (.some(let selector), false):
                    guard allowed else { throw Self.unguardedCaptureRefusal() }
                    capture = .clip(try await Self.clip(engine, tab, selector))
                case (nil, true):
                    guard allowed else { throw Self.unguardedCaptureRefusal() }
                    capture = .fullPage
                case (nil, false):
                    guard allowed else { throw Self.unguardedCaptureRefusal() }
                    capture = .viewport
                }
                if masked {
                    let mask = try await Self.run(engine, .evaluate(BrowserPageScripts.captureMask), tab)
                    if let message = mask["error"]?.stringValue {
                        _ = try? await Self.run(engine, .evaluate(BrowserPageScripts.captureUnmask), tab)
                        throw ControlError(code: "capture_unmasked", message: message)
                    }
                }
                let shot: JSONValue
                do { shot = try await Self.run(engine, .screenshot(capture), tab) } catch {
                    if masked { _ = try? await Self.run(engine, .evaluate(BrowserPageScripts.captureUnmask), tab) }
                    throw error
                }
                if masked { _ = try? await Self.run(engine, .evaluate(BrowserPageScripts.captureUnmask), tab) }
                var result = Self.base(tab)
                for key in ["path", "png_base64", "width", "height"] { result.updateValue(shot[key] ?? .null, forKey: key) }
                if let selector { result["selector"] = .string(selector) }
                return .object(result)
            }.withDeadline(.fixed(Self.screenshotDeadline)),
        ]
    }

    /// The app control plane does not know the browser host's vault, TOTP or per-tab typed-secret
    /// values, so a raw pixel capture cannot reproduce its fail-closed mask.
    static func unguardedCaptureRefusal() -> ControlError {
        .personOnly()
    }

    /// Whether the tab shows a page served from this machine's loopback address (`http` or `https`
    /// on 127.0.0.1, ::1 or localhost), read from the page engine itself, so a CI test build's
    /// gallery pages can be captured and nothing else. Any other URL, or none, is not.
    static func servesLoopbackPage(_ engine: any BrowserPageEngine, _ tab: Tab) async throws -> Bool {
        let state = try await run(engine, .state, tab)
        return isLoopbackPageURL(state["url"]?.stringValue)
    }

    static func isLoopbackPageURL(_ url: String?) -> Bool {
        guard let url, let parts = URLComponents(string: url), parts.user == nil, parts.password == nil,
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
    }

    static func waitCondition(_ call: ControlCall) throws -> BrowserPageScripts.WaitCondition {
        let params = call.request.params
        func text(_ key: String) -> String? { params[key]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } }
        if let selector = text("selector") { return .selector(selector) }
        if let url = text("url_contains") { return .urlContains(url) }
        if let needle = text("text_contains") { return .textContains(needle) }
        if let state = text("load_state")?.lowercased() {
            guard ["interactive", "complete"].contains(state) else {
                throw ControlError.invalidParams(ControlStrings.format("control.error.waitLoadState",
                                                                      "load_state must be interactive or complete, not %@", state))
            }
            return .loadState(state)
        }
        if let expression = text("function") { return .function(expression) }
        return .loadState("complete")
    }

    static func waitTimeout(_ call: ControlCall) throws -> Int {
        guard let raw = call.request.params["timeout_ms"], raw != .null else { return defaultWaitMilliseconds }
        guard let value = raw.intValue, (1...maximumWaitMilliseconds).contains(value) else {
            throw ControlError.invalidParams(ControlStrings.format("control.error.waitTimeoutRange",
                                                                  "timeout_ms must be a whole number from 1 to %@", String(maximumWaitMilliseconds)))
        }
        return value
    }

    /// Waits in the page until `condition` holds, in page waits of at most
    /// ``pageWaitChunkMilliseconds``. A navigation ends the page's wait with
    /// an engine error; the wait then starts again in the new page, spaced
    /// by ``Backoff``, for the rest of the time.
    static func waitUntil(_ engine: any BrowserPageEngine, _ tab: Tab, _ condition: BrowserPageScripts.WaitCondition,
                          timeoutMs: Int, method: String) async throws {
        let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
        var backoff = Backoff(initial: .milliseconds(50), maximum: .milliseconds(500))
        var lastError: String?
        while ContinuousClock.now < deadline {
            // A disconnected client cancels the handler; the chunk deadline does not see it.
            try Task.checkCancellation()
            // A whole, finite number of milliseconds; anything else (no case today) waits one full chunk.
            let remaining = Int(exactly: ((deadline - .now).inSeconds * 1000).rounded(.up)) ?? pageWaitChunkMilliseconds
            let chunk = min(remaining, pageWaitChunkMilliseconds)
            let started = ContinuousClock.now
            do {
                // The page's own timer ends the wait; this bounds an engine that never answers.
                let value = try await ControlDeadline.shared.run(method: method, deadline: .now + .milliseconds(chunk) + .seconds(1)) {
                    try await Self.run(engine, .evaluateAsync(BrowserPageScripts.waitScript(condition, timeoutMs: chunk)), tab)
                }["value"]
                if value?["met"]?.boolValue == true { return }
                lastError = value?["error"]?.stringValue ?? lastError
                // A page wait that ended before its timer did not wait (no answer, a
                // page that is not running yet): space the next one.
                if ContinuousClock.now - started < .milliseconds(chunk) {
                    // concurrency-allow: Backoff's async sleep spaces retries after a failure; it blocks no thread
                    try await backoff.wait(owner: method)
                }
            } catch let error as ControlError where error.code == "js_error" && error.message.contains("SyntaxError") {
                throw ControlError(code: "js_error",
                                   message: ControlStrings.format("control.error.waitCondition", "Wait condition could not be evaluated: %@", error.message),
                                   data: ["timeout_ms": JSONValue(timeoutMs)])
            } catch let error as ControlError where ["js_error", "app_error", "unavailable", "timeout"].contains(error.code) {
                // The page navigated, is still starting, or never answered. The loop ends at the deadline.
                lastError = error.message
                // concurrency-allow: Backoff's async sleep spaces retries after a failure; it blocks no thread
                try await backoff.wait(owner: method)
            }
        }
        var data: [String: JSONValue] = ["timeout_ms": JSONValue(timeoutMs)]
        if let lastError { data["last_error"] = .string(lastError) }
        throw ControlError(code: "timeout", message: ControlStrings.text("control.error.waitTimeout", "Condition not met before timeout"), data: .object(data))
    }

    static func clip(_ engine: any BrowserPageEngine, _ tab: Tab, _ selector: String) async throws -> BrowserPageClip {
        let value = try await run(engine, .evaluate(BrowserPageScripts.elementClip(selector)), tab)["value"] ?? .null
        if let error = value["error"]?.stringValue {
            throw ControlError(code: "not_found", message: error, data: ["selector": .string(selector)])
        }
        let rect = value["value"] ?? .null
        func number(_ key: String) -> Double { rect[key]?.doubleValue ?? 0 }
        return BrowserPageClip(x: number("x"), y: number("y"), width: number("width"), height: number("height"),
                               viewportWidth: number("viewport_width"), viewportHeight: number("viewport_height"))
    }
}
