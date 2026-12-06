// DEBUG only: mock mode's browser and simulator tabs on the real streamed path, with faults, for the
// in-action states report (cmuxterm-hq reports/ios-states).
#if DEBUG && os(iOS)
import CmuxMobileAgentChat
import CmuxMobileBrowserStream
import CmuxMobileTransport
import CmuxMobileWorkspaces
import Foundation
import os

/// Mock mode's browser tabs on the production streamed browser (`StreamedBrowserModel` and its page),
/// with the Mac faked by an in-process transport that fails the way a Mac does. Mock mode has no
/// browser link, so its browser tabs are plain local web views; with a `browser.*` or `simulator.*`
/// fault, `StreamedBrowserDirectory` gets this transport as its opener and the tabs stream.
///
/// - `browser.open=hang|no-host|no-link|old-mac|error|evict-during-open`: opening the page never
///   answers / the Mac has no browser host / no link / an old Mac / an unknown error / the Mac stops
///   the page while the open is on its way.
/// - `browser.stream=stall-once|stalled|replaced|evicted|ended|link-lost`: the opened page's stream
///   stalls once (and the reopen hangs), stalls every time, is taken by another device, is stopped
///   by the Mac every time, is ended by the Mac, or its link drops.
/// - `browser.refuse=CODE`: the Mac refuses a navigation of the open page (`rb.navigate.refused`).
/// - `browser.localhost=down|bad`: a page on this iPhone asks the Mac's `localhost`, and nothing
///   listens there / the Mac refuses the request.
/// - `simulator.open=hang|no-host|no-link`, `simulator.stream=replaced`: the same for a simulator tab.
enum MockBrowserFaults {
    static var asked: Bool {
        let raw = ProcessInfo.processInfo.environment["CMUX_MOBILE_FAULTS"] ?? ""
        return raw.contains("browser.") || raw.contains("simulator.")
    }

    @MainActor
    static func install() {
        // `chat.history=empty`: every agent chat starts with no history (a chat that referenced nothing yet).
        if MockFaults.mode("chat.history") == "empty" {
            AgentSessionDirectory.shared.makeSource = { summary in
                MockAgentSession(summary: summary, richFirstTurn: false, history: false)
            }
        }
        guard asked else { return }
        let transport = MockFaultBrowserTransport()
        StreamedBrowserDirectory.shared.opener = { transport }
        NativeBrowserTabs.shared.forwarder = StreamedBrowserDirectory.shared.localhost
        NativeBrowserTabs.shared.macForwardsLocalhost = { _ in true }
        NativeBrowserTabs.shared.mirrorAvailable = { _ in StreamedBrowserDirectory.shared.isLive }
        NativeBrowserTabs.shared.macName = { _ in "Aziz's Mac Studio" }
    }
}

final class MockFaultBrowserTransport: BrowserStreamOpening, Sendable {
    private let opens = OSAllocatedUnfairLock(initialState: 0)

    func openBrowser(tab: String, url: String?, sink: any BrowserStreamSink) async throws -> any BrowserStreamConnection {
        let count = opens.withLock { $0 += 1; return $0 }
        try await Self.open(MockFaults.mode("browser.open"), sink: sink)
        let stream = MockFaults.mode("browser.stream")
        // `stall-once`: the first stream stalls; the reopen never answers.
        if stream == "stall-once", count > 1 { try await Self.hang() }
        return MockFaultBrowserConnection(sink: sink, stream: stream, refuse: MockFaults.mode("browser.refuse"))
    }

    func openSurface(tab: String, sink: any BrowserStreamSink) async throws -> any BrowserStreamConnection {
        try await Self.open(MockFaults.mode("simulator.open"), sink: sink)
        return MockFaultBrowserConnection(sink: sink, stream: MockFaults.mode("simulator.stream"), refuse: nil)
    }

    func openLocalhost(port: UInt16) async throws -> any LinkChannel {
        switch MockFaults.mode("browser.localhost") {
        case "bad"?: throw LinkError(code: "bad_request", message: "The Mac refused this request.")
        default: throw LinkError(code: "unavailable", message: "Nothing is listening on port \(port) on this Mac.")
        }
    }

    private static func open(_ mode: String?, sink: any BrowserStreamSink) async throws {
        switch mode {
        case "hang"?: try await hang()
        case "no-host"?: throw LinkError(code: "no_browser_host", message: "")
        case "no-surface-host"?: throw LinkError(code: "no_surface_host", message: "This Mac does not stream simulators")
        case "no-link"?: throw LinkError(code: "no-link", message: "Not connected to the Mac")
        case "old-mac"?: throw LinkError(code: "forbidden", message: "only http, https and about:blank load")
        case "error"?: throw MockBrowserOpenFailure()
        case "evict-during-open"?:
            // The Mac stops the page (its host limit) before the open returns.
            sink.browserClosed(code: "evicted", reason: "")
            try await Task.sleep(for: .milliseconds(300))
        default: break
        }
    }

    private static func hang() async throws {
        try await Task.sleep(for: .seconds(3_600))
        throw CancellationError()
    }
}

private struct MockBrowserOpenFailure: Error {}

/// One opened stream: the Mac welcomes it and applies the screen, then does what the fault says.
private final class MockFaultBrowserConnection: BrowserStreamConnection, Sendable {
    private let task = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    init(sink: any BrowserStreamSink, stream: String?, refuse: String?) {
        let started = Task {
            do {
                try await Task.sleep(for: .milliseconds(300))
                sink.browserMessage(Data(#"{"t":"welcome","caps":[]}"#.utf8))
                sink.browserMessage(Data(#"{"t":"rb.screen_applied"}"#.utf8))
                try await Task.sleep(for: .seconds(1))
                if let refuse {
                    sink.browserMessage(Data(#"{"t":"rb.navigate.refused","code":"\#(refuse)"}"#.utf8))
                }
                switch stream {
                case "stall-once"?, "stalled"?: sink.browserClosed(code: "stalled", reason: "")
                case "replaced"?: sink.browserClosed(code: "replaced", reason: "")
                case "evicted"?: sink.browserClosed(code: "evicted", reason: "")
                case "link-lost"?: sink.browserClosed(code: "link_lost", reason: "")
                case "ended"?: sink.browserMessage(Data(#"{"t":"ended"}"#.utf8))
                default: break
                }
            } catch {}
        }
        task.withLock { $0 = started }
    }

    func send(message: Data) throws {}
    func send(input: Data, mustDeliver: Bool) throws {}
    func requestKeyframe() {}
    func noteDecode(micros: UInt32) {}
    func stats() -> BrowserStreamStats { BrowserStreamStats() }
    func nowMicros() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1_000 }
    func close() { task.withLock { $0?.cancel() } }
}
#endif
