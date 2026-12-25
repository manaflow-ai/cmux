import CmuxMobileTransport
import CoreGraphics
import Foundation
import os

private let log = Logger(subsystem: "dev.cmux.mobile", category: "browser-cards")

/// When one capture has its picture: the page finished loading and has been painted since the
/// load began, then `settle` more for what lands after (fonts, images); a page that never
/// finishes is taken as it is at `loadCap`, if it painted at all. A pure rule of what the Mac
/// reported and when.
struct BrowserCardCaptureProgress: Equatable, Sendable {
    static let settle: Double = 0.7
    /// From the open to the Mac's welcome (a browser host's first start takes seconds).
    static let openCap: Double = 20
    /// From the navigation to the picture.
    static let loadCap: Double = 10

    enum Verdict: Equatable, Sendable {
        /// Nothing to do before `until` (seconds on the capture's clock).
        case wait(until: Double)
        case take
        case fail(String)
    }

    let target: String
    let startedAt: Double
    private(set) var navigatedAt: Double?
    private(set) var sawLoading = false
    private(set) var loadedAt: Double?
    private(set) var paints = 0

    init(target: String, startedAt: Double) {
        self.target = target
        self.startedAt = startedAt
    }

    /// The navigation to `target` was sent.
    mutating func navigated(at now: Double) { navigatedAt = now }

    /// The Mac's `rb.page`. The host's page from before the navigation (blank, or the last
    /// capture's) reports too: only a load that began after the navigation counts.
    mutating func page(url: String, loading: Bool, at now: Double) {
        guard navigatedAt != nil else { return }
        if loading {
            sawLoading = true
            loadedAt = nil
        } else if sawLoading || url == target {
            if loadedAt == nil { loadedAt = now }
        }
    }

    /// A picture was decoded.
    mutating func painted() {
        if sawLoading || loadedAt != nil { paints += 1 }
    }

    func verdict(at now: Double) -> Verdict {
        guard let navigatedAt else {
            return now >= startedAt + Self.openCap ? .fail("the Mac did not open the page in time") : .wait(until: startedAt + Self.openCap)
        }
        let cap = navigatedAt + Self.loadCap
        if let loadedAt, paints > 0 {
            return now >= loadedAt + Self.settle ? .take : .wait(until: min(loadedAt + Self.settle, cap))
        }
        guard now >= cap else { return .wait(until: cap) }
        // Still loading at the cap: what it shows so far is the page, as it would open.
        return sawLoading && paints > 0 ? .take : .fail("the page did not load in time")
    }
}

/// One capture: a hidden page on the Mac at `url`, laid out at `screen`, until it has a picture.
///
/// It streams as a browser tab does, with two differences: its video always rides its own
/// channel (it never takes the link's media lane from the page on screen), and nothing shows it.
/// The Mac's host for it is a preview host (`hostKey`): the Mac starts it only when that stops
/// no other host, starts it blank (it is sent to the address, so the address loads once) and
/// stops it when this capture's stream closes, so nothing of the page stays on the Mac.
@MainActor
final class BrowserCardCapture {
    enum Outcome: Sendable {
        case picture(CGImageBox, page: String?, background: RemoteBrowserColor?)
        case failed(String)
        /// The link or its Mac takes no previews (a demo link, a Mac with no browser host).
        case unavailable
        /// The Mac has no browser host free, or needed this one's room for a page.
        case noRoom
        case cancelled
    }

    typealias Open = @Sendable (_ sink: any BrowserStreamSink) async throws -> any BrowserStreamConnection

    let hostKey: String
    let url: URL
    let screen: RemoteBrowserWire.Screen
    private let open: Open
    private let clock: any Clock<Duration>
    private let seconds: @MainActor () -> Double
    private let wire = RemoteBrowserWire()
    private let decoder = BrowserVideoDecoder()
    private var progress: BrowserCardCaptureProgress
    private var connection: (any BrowserStreamConnection)?
    private var sink: CaptureSink?
    private var welcomed = false
    /// The Mac's welcome came (it can come before the open returns its stream).
    private var welcomeSeen = false
    private var page: String?
    private var background: RemoteBrowserColor?
    private var wake: Task<Void, Never>?
    private var finished = false
    private var done: CheckedContinuation<Outcome, Never>?

    init(hostKey: String, url: URL, screen: RemoteBrowserWire.Screen, open: @escaping Open,
         clock: any Clock<Duration> = ContinuousClock(),
         seconds: @escaping @MainActor () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        self.hostKey = hostKey
        self.url = url
        self.screen = screen
        self.open = open
        self.clock = clock
        self.seconds = seconds
        progress = BrowserCardCaptureProgress(target: url.absoluteString, startedAt: seconds())
    }

    /// Runs the capture to its picture, its failure, or `cancel()`.
    func run() async -> Outcome {
        await withCheckedContinuation { continuation in
            done = continuation
            start()
        }
    }

    /// Ends the capture now: its stream closes at once.
    func cancel() { finish(.cancelled) }

    private func start() {
        let sink = CaptureSink(capture: self, decoder: decoder)
        self.sink = sink
        decoder.shown = { [weak self] _ in
            Task { @MainActor in self?.painted() }
        }
        let open = open
        // task-owner: one dial per capture; the result lands on the main actor
        Task { [weak self] in
            do {
                let connection = try await open(sink)
                guard let self, !self.finished else {
                    connection.close()
                    return
                }
                self.opened(connection)
            } catch {
                let code = (error as? LinkError)?.code
                if LinkErrorText.noBrowserHost(error) || code == "no_previews" {
                    self?.finish(.unavailable)
                } else if let code, Self.noRoomCodes.contains(code) {
                    self?.finish(.noRoom)
                } else {
                    self?.finish(.failed(LinkErrorText.describe(error)))
                }
            }
        }
        step()
    }

    private func opened(_ connection: any BrowserStreamConnection) {
        self.connection = connection
        // Not a page on screen: it does not hold the media session beside the link open.
        connection.setVisible(false)
        decoder.requestKeyframe = { [weak connection] in connection?.requestKeyframe() }
        decoder.now = { [weak connection] in connection?.nowMicros() ?? 0 }
        if welcomeSeen { openPage() }
    }

    /// The page is asked for once the stream is open and welcomed: at this phone's page size, a
    /// few frames a second, shown (the host paints only a page it is told is shown), at `url`.
    private func openPage() {
        guard let connection, !welcomed else { return }
        welcomed = true
        try? connection.send(message: wire.open(tab: hostKey, viewer: "phone", screen: screen, maxFPS: 10))
        try? connection.send(message: wire.visibility(true))
        try? connection.send(message: wire.navigate(url.absoluteString))
        progress.navigated(at: seconds())
        step()
    }

    fileprivate func received(_ json: [String: Any], from sink: CaptureSink) {
        guard sink === self.sink, !finished else { return }
        switch json["t"] as? String {
        case "welcome":
            welcomeSeen = true
            openPage()
        case "refused", "ended":
            finish(.failed(json["reason"] as? String ?? "the Mac ended the page"))
        case "rb.navigate.refused":
            finish(.failed(json["reason"] as? String ?? "the Mac did not load the address"))
        case "rb.page":
            guard let reported = RemoteBrowserPage(json: json) else { return }
            if !reported.url.isEmpty, reported.url != "about:blank" {
                page = reported.url
                if let color = reported.background { background = color }
            }
            progress.page(url: reported.url, loading: reported.loading, at: seconds())
            step()
        case "rb.dialog.show":
            // Nobody is there to answer the page's alert: it is dismissed, so the page goes on.
            if let token = (json["token"] as? NSNumber)?.uint64Value {
                try? connection?.send(message: wire.dialogResult(token: token, accept: false, text: nil))
            }
        case "rb.menu.show":
            if let token = (json["token"] as? NSNumber)?.uint64Value {
                try? connection?.send(message: wire.menuResult(token: token, choice: .cancel))
            }
        case "rb.open_tab":
            // A page that opens a tab by itself opens none from a preview.
            if let request = RemoteBrowserOpenTab(json: json) {
                try? connection?.send(message: wire.openTabResult(request: request.request, tab: nil, refused: "refused"))
            }
        case "rb.state" where ["crashed", "closed"].contains(json["state"] as? String ?? ""), "rb.closed":
            finish(.failed("the page closed"))
        default:
            break
        }
    }

    /// The Mac's words for "no host for a preview now": none is free (`no_room`), or a page
    /// needed this one's room (`evicted`).
    static let noRoomCodes: Set<String> = ["no_room", "evicted"]

    fileprivate func closed(code: String, reason: String, from sink: CaptureSink) {
        guard sink === self.sink else { return }
        connection = nil
        finish(Self.noRoomCodes.contains(code) ? .noRoom : .failed(reason.isEmpty ? code : reason))
    }

    private func painted() {
        guard !finished else { return }
        progress.painted()
        step()
    }

    /// Looks at the progress: takes the picture, gives up, or waits for the next moment that
    /// could change the answer (a UI bound on a page that reports nothing more, not a wait for it).
    private func step() {
        guard !finished else { return }
        wake?.cancel()
        wake = nil
        let now = seconds()
        switch progress.verdict(at: now) {
        case .take:
            take()
        case .fail(let reason):
            finish(.failed(reason))
        case .wait(let until):
            let clock = clock
            let wait = Duration.milliseconds(Int((max(0, until - now) * 1000).rounded(.up)) + 1)
            // task-owner: this capture's next look; cancelled by the next event and at its end
            wake = Task { [weak self] in
                do { try await clock.sleep(for: wait) } catch { return }
                self?.step()
            }
        }
    }

    private func take() {
        let page = page
        let background = background
        decoder.lastPicture { [weak self] pixels in
            let image = pixels.flatMap { CGImageBox($0) }
            Task { @MainActor in
                guard let self else { return }
                if let image {
                    self.finish(.picture(image, page: page, background: background))
                } else {
                    self.finish(.failed("no picture"))
                }
            }
        }
    }

    private func finish(_ outcome: Outcome) {
        guard !finished else { return }
        finished = true
        wake?.cancel()
        wake = nil
        // The Mac stops the preview's host when its stream closes.
        connection?.close()
        connection = nil
        sink = nil
        decoder.shown = { _ in }
        decoder.reset()
        if case .failed(let reason) = outcome {
            log.notice("card capture \(self.hostKey, privacy: .public): \(reason, privacy: .public)")
        }
        done?.resume(returning: outcome)
        done = nil
    }
}

/// Receives on a library thread and hops to the capture.
private final class CaptureSink: BrowserStreamSink, @unchecked Sendable {
    weak var capture: BrowserCardCapture?
    private let decoder: BrowserVideoDecoder

    @MainActor init(capture: BrowserCardCapture, decoder: BrowserVideoDecoder) {
        self.capture = capture
        self.decoder = decoder
    }

    func browserFrame(_ frame: BrowserStreamFrame) {
        guard frame.stream == 0 else { return }
        decoder.submit(frame: frame.frame, accessUnit: frame.accessUnit, keyframe: frame.keyframe,
                       receivedMicros: frame.receivedMicros, ageMicros: frame.ageMicros)
    }

    func browserMessage(_ json: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else { return }
        nonisolated(unsafe) let message = object
        Task { @MainActor [weak self] in
            guard let self, let capture = self.capture else { return }
            capture.received(message, from: self)
        }
    }

    func browserClosed(code: String, reason: String) {
        Task { @MainActor [weak self] in
            guard let self, let capture = self.capture else { return }
            capture.closed(code: code, reason: reason, from: self)
        }
    }
}
