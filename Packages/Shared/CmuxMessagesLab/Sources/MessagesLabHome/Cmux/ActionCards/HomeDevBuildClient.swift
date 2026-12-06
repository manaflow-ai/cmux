import AppKit
import CmuxEgress
import Foundation
import OSLog

/// cmux: the dev build cards' live state, from the dev build opener on this Mac (`http://127.0.0.1:17320`).
///
/// - `GET /_cmux-hq/builds/<tag>/events` is a Server-Sent Events stream: the state now, then one
///   event per change, pushed by the opener (no polling here). One stream per watched tag, for the
///   newest ``maxWatches`` cards and each card clicked while its download runs. A stream that ends
///   connects again after a short, growing pause while its card is still watched.
/// - `POST /_cmux-hq/builds/<tag>/open` (`X-Cmux-Hq-Control: open-build`) opens the installed build,
///   or downloads it and opens it when ready. Its own window comes up as a launched app does; no
///   browser tab, no page in Home's dock.
///
/// An older opener without these routes refuses them (400, 404 or 405): a click then hands the link
/// to the system, as before. Main actor; the streams read on URLSession's queue and hop here per event.
@MainActor
final class HomeDevBuildClient {
    static let maxWatches = 8
    static let log = Logger(subsystem: "com.cmuxterm.app.next", category: "home.devbuild")
    /// The pause before a stream connects again: 1 s, doubling to 30 s; an event resets it.
    static func retryDelay(attempt: Int) -> Duration {
        .seconds(min(30, 1 << min(5, max(0, attempt))))
    }

    /// The latest state per tag. Read by ``HomeProjection/refreshActionCards()``.
    private(set) var states: [String: HomeActionCardState] = [:]
    /// A state changed (the projection redraws the cards).
    var onChange: (() -> Void)?
    /// Hands a link to the system (an older opener's page opens the build). Tests replace it.
    var openLink: (URL) -> Void = { NSWorkspace.shared.open($0) }

    private var streams: [String: Task<Void, Never>] = [:]
    /// Tags opened from a card: they keep their stream while it runs, even when older than the newest.
    private var opened: Set<String> = []
    /// When an answer said the opener on this Mac lacks the card routes. For ``olderOpenerPause`` after it, clicks
    /// open the link as before and no streams start; then the opener is asked again (it may have been updated).
    private var olderOpenerAt: ContinuousClock.Instant?
    static let olderOpenerPause = Duration.seconds(300)
    /// The clock for ``olderOpenerPause`` (tests: a later instant).
    var now: () -> ContinuousClock.Instant = { ContinuousClock.now }
    private var olderOpener: Bool {
        guard let olderOpenerAt else { return false }
        if now() - olderOpenerAt < Self.olderOpenerPause { return true }
        self.olderOpenerAt = nil
        return false
    }
    private let base: URL
    /// Made on first use and released by ``stop()``.
    private var urlSession: URLSession?

    init(base: URL = HomeActionCards.openerBase) {
        self.base = base
    }

    private var session: URLSession {
        if let urlSession { return urlSession }
        let config = URLSessionConfiguration.ephemeral
        // A stream is quiet between events (an installed build may say nothing for hours).
        config.timeoutIntervalForRequest = 6 * 60 * 60
        config.timeoutIntervalForResource = 24 * 60 * 60
        config.connectionProxyDictionary = [:]
        let made = CmuxEgress.session(site: "MessagesLabHome.HomeDevBuildClient", configuration: config)
        urlSession = made
        return made
    }

    /// Whether an answer says the opener lacks the card routes.
    nonisolated static func isOlderOpener(status: Int) -> Bool {
        status == 400 || status == 404 || status == 405
    }

    // MARK: Watch

    /// Keeps one stream per tag in `tags` (and per opened tag); ends the others.
    func watch(_ tags: [String]) {
        let wanted = Set(tags).union(opened)
        for (tag, task) in streams where !wanted.contains(tag) {
            task.cancel()
            streams[tag] = nil
        }
        guard !olderOpener else { return }
        for tag in tags where streams[tag] == nil { startStream(tag) }
    }

    func stop() {
        streams.values.forEach { $0.cancel() }
        streams = [:]
        opened = []
        olderOpenerAt = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil
    }

    private func startStream(_ tag: String) {
        let url = base.appendingPathComponent("_cmux-hq/builds/\(tag)/events")
        var request = URLRequest(url: url)
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let session = session
        // task-owner: one event stream per watched card, cancelled by watch/stop; it connects
        // again after a stream ends until then.
        streams[tag] = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                do {
                    let (bytes, response) = try await session.bytes(for: request)
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    if Self.isOlderOpener(status: status) {
                        self?.olderOpenerFound()
                        return
                    }
                    if status == 200 {
                        for try await line in bytes.lines {
                            guard line.hasPrefix("data:"), let state = Self.state(fromEvent: String(line.dropFirst(5))) else { continue }
                            attempt = 0
                            self?.apply(state, tag: tag)
                        }
                    }
                } catch is CancellationError {
                    return
                } catch let error as URLError where error.code == .cancelled {
                    return
                } catch {
                    Self.log.notice("dev build stream for \(tag, privacy: .public) ended: \(error.localizedDescription, privacy: .public)")
                }
                // Intentional bounded pause before connecting again (the opener restarted or is not running).
                do { try await Task.sleep(for: Self.retryDelay(attempt: attempt)) } catch { return }
                attempt += 1
            }
        }
    }

    /// An opener without the card routes: no streams until ``olderOpenerPause`` passes (``watch(_:)`` starts them).
    private func olderOpenerFound() {
        olderOpenerAt = now()
        streams.values.forEach { $0.cancel() }
        streams = [:]
    }

    private func apply(_ state: HomeActionCardState, tag: String) {
        // An event that only repeats "absent" must not undo the optimistic Opening of a click.
        if states[tag]?.phase == .opening, state.phase == .absent || state.phase == .installed { return }
        guard states[tag] != state else { return }
        states[tag] = state
        if !state.isBusy, state.phase != .opening { opened.remove(tag) }
        onChange?()
    }

    /// One event's JSON as a card state; nil when it is not one.
    nonisolated static func state(fromEvent data: String) -> HomeActionCardState? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(data.utf8)) as? [String: Any],
              let raw = object["state"] as? String else { return nil }
        var state = HomeActionCardState()
        state.percent = object["percent"] as? Int
        state.receivedBytes = (object["receivedBytes"] as? NSNumber)?.int64Value
        state.totalBytes = (object["totalBytes"] as? NSNumber)?.int64Value
        let detail = object["detail"] as? String
        switch raw {
        case "absent": state.phase = .absent
        case "installed": state.phase = .installed
        case "checking": state.phase = .checking
        case "downloading": state.phase = .downloading
        case "preparing": state.phase = .preparing
        case "ready": state.phase = .ready
        case "fleet_publishing", "fleet_building", "fleet_waiting":
            state.phase = .fleet
        case "unavailable":
            state.phase = .failed
            state.detail = detail ?? CmuxStrings.actionCardUnavailable
        case "fleet_superseded":
            state.phase = .failed
            state.detail = detail.map { CmuxStrings.actionCardSuperseded($0) } ?? CmuxStrings.actionCardFailed
        default:
            state.phase = .failed
            state.detail = detail
        }
        return state
    }

    // MARK: Open

    /// The card's click: open the build (a running one comes to the front), or download it and open it.
    func open(_ tag: String, link: URL) {
        guard !olderOpener else {
            openLink(link)
            return
        }
        opened.insert(tag)
        if streams[tag] == nil { startStream(tag) }
        // A ready build only comes to the front: its card keeps Show (the opener may send no event for it).
        if states[tag]?.isBusy != true, states[tag]?.phase != .ready {
            states[tag] = HomeActionCardState(phase: .opening)
            onChange?()
        }
        let request = HomeDevBuildLink.openRequest(tag, base: base)
        // The request is made here, at once: ``stop()`` invalidates the session, and a request made on it after that
        // raises (a click's task that had not run yet did, in a test). Invalidation cancels this one instead.
        let task = session.dataTask(with: request) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let outcome = data.flatMap { (try? JSONSerialization.jsonObject(with: $0) as? [String: Any])?["outcome"] as? String }
            let failed = error != nil, cancelled = (error as? URLError)?.code == .cancelled
            // task-owner: one hop per click's answer; it ends at once.
            Task { @MainActor [weak self] in
                if cancelled { return }
                if failed { self?.openFailed(tag, reason: CmuxStrings.actionCardNoOpener) }
                else { self?.openAnswered(tag, status: status, outcome: outcome, link: link) }
            }
        }
        task.resume()
    }

    private func openAnswered(_ tag: String, status: Int, outcome: String?, link: URL) {
        switch status {
        case 200..<300:
            // "opened": the stream sends ready once the app has launched; without a stream, show it now.
            // "restoring": the stream reports the download, then ready.
            if outcome == "opened", streams[tag] == nil { apply(HomeActionCardState(phase: .ready), tag: tag) }
        case _ where Self.isOlderOpener(status: status):
            // An opener without the card routes: its own page opens the build, as the link always did.
            olderOpenerFound()
            opened.remove(tag)
            openLink(link)
            states[tag] = HomeActionCardState(phase: .unknown)
            onChange?()
        default:
            openFailed(tag, reason: CmuxStrings.actionCardFailed + " (HTTP \(status))")
        }
    }

    private func openFailed(_ tag: String, reason: String) {
        opened.remove(tag)
        states[tag] = HomeActionCardState(phase: .failed, detail: reason)
        onChange?()
    }
}
