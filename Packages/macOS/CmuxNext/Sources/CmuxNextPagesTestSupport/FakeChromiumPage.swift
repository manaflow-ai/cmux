public import AppKit
public import CmuxNextPages
public import Foundation

/// A ``PageChromiumPage`` that records the host's calls, for tests of anything that shows a page in
/// Chromium.
///
/// It is the one test double of ``PageChromiumPage``: when the protocol gains a requirement, this
/// file is the only one to change, and the protocol's own test target (`CmuxNextPagesTests`)
/// compiles it. A test that needs a special answer sets ``answer`` instead of writing its own
/// conformance (a private copy missed `setSeeThrough(_:)` and broke the test build, 2026-10-21).
///
/// ```swift
/// let hosting = FakeChromiumHosting()
/// let page = FakeChromiumPage()
/// page.answer = { method, _ in method == "Runtime.evaluate" ? #"{"result":{}}"# : nil }
/// ```
@MainActor
public final class FakeChromiumPage: PageChromiumPage {
    /// The view the host places where the page shows.
    public let contentView = NSView()
    /// The handler the host sets for the page's events.
    public var onEvent: ((PageChromiumEvent) -> Void)?
    /// The answerer the host sets for the page's dynamic paths.
    public var resources: (@MainActor (URL, String?) async -> PageChromiumResponse)?
    /// The holes the host last asked for, in ``contentView``'s coordinates.
    public var occlusionRects: [CGRect] = []
    /// Whether the page reports its pixels in the host window's layer tree (layer hosting); off: Chromium's child window.
    public var drawsInHostLayer = false
    /// Every DevTools call, in order.
    public private(set) var calls: [(method: String, params: [String: any Sendable])] = []
    /// Deadlines requested by long-lived DevTools calls.
    public private(set) var devToolsTimeouts: [Duration] = []
    #if DEBUG || CMUX_BENCH_HOOKS
    /// Native input requests, in view points from the top-left.
    public private(set) var nativePresses: [NSPoint] = []
    /// Whether this fake has a live native input target.
    public var acceptsNativePress = false
    #endif
    /// Every URL the host loaded, in order.
    public private(set) var loaded: [URL] = []
    /// The last zoom the host set; nil before any.
    public private(set) var zoom: Double?
    /// Whether the host closed the page.
    public private(set) var closed = false
    /// Every visibility value requested by the host.
    public private(set) var visibility: [Bool] = []
    /// The last ``setAnswersFileChooser(_:)``; nil before any.
    public private(set) var answersFileChooser: Bool?
    /// The last ``setSeeThrough(_:)``; nil before any.
    public private(set) var seeThrough: Bool?
    /// ``seeThrough`` when the first document loaded.
    public private(set) var seeThroughAtFirstLoad: Bool??
    /// The URL the sender check (`[location.href, window === window.top]`) answers.
    public var senderURL = "cmux-page://test.plain/index.html"
    /// Whether the sender check answers that the sender is the top frame.
    public var senderIsTop = true
    /// Runs after each call (tests wait on it).
    public var onCall: (() -> Void)?
    /// Answers a call by its method and params before the defaults (nil: the defaults answer).
    public var answer: ((_ method: String, _ params: [String: any Sendable]) -> String?)?
    /// Runs when the host closes the page.
    public var onClose: (() -> Void)?
    /// Runs after each ``load(_:)`` and ``reload()``, once it is recorded: a new document starts.
    public var onNavigate: (() -> Void)?
    /// The page's own area and its docked DevTools' area (``contentView`` coordinates), while a
    /// test has DevTools docked beside the page; nil: no docked DevTools.
    public var dockedDevTools: (page: CGRect, devTools: CGRect)?
    /// What ``devToolsImage()`` answers: Chromium's image of the docked DevTools; nil: none.
    public var devToolsPicture: CGImage?

    /// ``devToolsPicture``.
    public func devToolsImage() async -> CGImage? { devToolsPicture }

    /// Makes a page with no calls yet.
    public init() {}

    /// How many DevTools calls were sent before the first of their answers was awaited; nil before any
    /// call. A ``devTools(_:params:)`` call is sent and awaited at once; ``startDevTools(_:params:)``
    /// calls are awaited when their caller awaits them (a pipelined setup sends them all first).
    public private(set) var sentBeforeFirstAwait: Int?

    /// Records the call and answers it: ``answer`` first, then the sender check, then an empty result.
    public func devTools(_ method: String, params: [String: any Sendable]) async throws -> String {
        calls.append((method, params))
        if sentBeforeFirstAwait == nil { sentBeforeFirstAwait = calls.count }
        defer { onCall?() }
        return reply(method, params)
    }

    /// Records the call now, answers it as ``devTools(_:params:)`` does, and hands the answer over
    /// when it is awaited.
    public func startDevTools(_ method: String, params: [String: any Sendable]) -> @MainActor () async throws -> String {
        calls.append((method, params))
        let answer = reply(method, params)
        onCall?()
        return { [weak self] in
            if let self, self.sentBeforeFirstAwait == nil { self.sentBeforeFirstAwait = self.calls.count }
            return answer
        }
    }

    private func reply(_ method: String, _ params: [String: any Sendable]) -> String {
        if let answered = answer?(method, params) { return answered }
        if method == "Page.addScriptToEvaluateOnNewDocument" { return #"{"identifier":"test-script"}"# }
        if method == "Runtime.evaluate", params["expression"] as? String == "globalThis" {
            return #"{"result":{"type":"object","className":"Window","objectId":"global-1"}}"#
        }
        if method == "Runtime.evaluate", params["expression"] as? String == "[location.href, window === window.top]" {
            return #"{"result":{"type":"object","value":["\#(senderURL)",\#(senderIsTop)]}}"#
        }
        return #"{"result":{}}"#
    }

    /// Records the requested deadline and delegates to the same answerer.
    public func devTools(_ method: String, params: [String: any Sendable], timeout: Duration) async throws -> String {
        devToolsTimeouts.append(timeout)
        return try await devTools(method, params: params)
    }

    #if DEBUG || CMUX_BENCH_HOOKS
    /// Records a native input request; no gesture is generated by the fake.
    public func debugPress(at point: NSPoint) -> Bool {
        nativePresses.append(point)
        return acceptsNativePress
    }
    #endif

    /// Records `url` in ``loaded``.
    public func load(_ url: URL) {
        if loaded.isEmpty { seeThroughAtFirstLoad = .some(seeThrough) }
        loaded.append(url)
        onNavigate?()
    }

    /// Records the value in ``seeThrough``.
    public func setSeeThrough(_ seeThrough: Bool) { self.seeThrough = seeThrough }
    /// Records the value in ``answersFileChooser``.
    public func setAnswersFileChooser(_ on: Bool) { answersFileChooser = on }
    /// How often the page was reloaded.
    public private(set) var reloads = 0
    /// Counts the reload in ``reloads``.
    public func reload() {
        reloads += 1
        onNavigate?()
    }
    /// Records the value in ``zoom``.
    public func setZoom(_ zoom: Double) { self.zoom = zoom }
    /// Every focus ask, in order.
    public private(set) var focusAsks: [Bool] = []
    /// Records the ask in ``focusAsks``.
    public func setFocused(_ focused: Bool) { focusAsks.append(focused) }
    /// Whether the page reports the keyboard (``PageChromiumPage/hasKeys``).
    public var hasKeys = false
    /// Does nothing.
    public func setVisible(_ visible: Bool) { visibility.append(visible) }

    /// Holds each ``whenNextFrameShown(_:)`` until ``showNextFrame()`` (the window's fence not answered yet); off, it
    /// answers at once, shown.
    public var holdsNextFrameShown = false
    /// The ``whenNextFrameShown(_:)`` asks held (``holdsNextFrameShown``).
    public private(set) var nextFrameWaiters: [@MainActor (Bool) -> Void] = []

    public func whenNextFrameShown(_ body: @escaping @MainActor (_ shown: Bool) -> Void) {
        guard holdsNextFrameShown else { return body(true) }
        nextFrameWaiters.append(body)
    }

    /// The window showed the page's next frame: answers every held ``whenNextFrameShown(_:)``.
    public func showNextFrame() {
        let waiting = nextFrameWaiters
        nextFrameWaiters = []
        waiting.forEach { $0(true) }
    }

    /// Sets ``closed`` and runs ``onClose``.
    public func close() {
        closed = true
        onClose?()
    }
}
