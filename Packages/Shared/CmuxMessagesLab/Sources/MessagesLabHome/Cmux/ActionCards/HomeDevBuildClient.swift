import AppKit
import CmuxEgress
import Foundation
import OSLog

/// cmux: the dev build cards' live state, from the cmux hq tag opener on this Mac
/// (`http://127.0.0.1:17320`, tools/cmux-hq in cmuxterm-hq).
///
/// - `GET /_cmux-hq/builds/<tag>/events` is a Server-Sent Events stream: the state now, then one
///   event per change of state or whole percent, pushed by the opener (no polling here). One stream
///   per watched tag, for the newest ``maxWatches`` cards only.
/// - `POST /_cmux-hq/builds/<tag>/open` (`X-Cmux-Hq-Control: open-build`) opens the installed build,
///   or downloads it and opens it when ready. Its own window comes up as a launched app does; no
///   browser tab, no page in Home's dock.
///
/// An older opener without these routes answers 404: the click then hands the link to the system
/// (the opener's own page in the default browser), as before. Main actor; the streams read on
/// URLSession's queue and hop here per event.
@MainActor
final class HomeDevBuildClient {
    static let maxWatches = 8
    static let log = Logger(subsystem: "com.cmuxterm.app.next", category: "home.devbuild")

    /// The latest state per tag. Read by ``HomeProjection/refreshActionCards()``.
    private(set) var states: [String: HomeActionCardState] = [:]
    /// A state changed (the projection redraws the cards).
    var onChange: (() -> Void)?

    private var streams: [String: Task<Void, Never>] = [:]
    /// Tags opened from a card: they keep their stream while it runs, even when older than the newest.
    private var opened: Set<String> = []
    private let base: URL
    private let session: URLSession

    init(base: URL = HomeActionCards.openerBase) {
        self.base = base
        let config = URLSessionConfiguration.ephemeral
        // A stream is quiet between events (an installed build may say nothing for hours): the idle
        // limit is long; a stream that ends is opened again by the next refresh or click.
        config.timeoutIntervalForRequest = 6 * 60 * 60
        config.timeoutIntervalForResource = 24 * 60 * 60
        config.connectionProxyDictionary = [:]
        session = CmuxEgress.session(site: "MessagesLabHome.HomeDevBuildClient", configuration: config)
    }

    // MARK: Watch

    /// Keeps one stream per tag in `tags` (and per opened tag); ends the others.
    func watch(_ tags: [String]) {
        let wanted = Set(tags).union(opened)
        for (tag, task) in streams where !wanted.contains(tag) {
            task.cancel()
            streams[tag] = nil
        }
        for tag in tags where streams[tag] == nil { startStream(tag) }
    }

    func stop() {
        streams.values.forEach { $0.cancel() }
        streams = [:]
        opened = []
    }

    private func startStream(_ tag: String) {
        let url = base.appendingPathComponent("_cmux-hq/builds/\(tag)/events")
        var request = URLRequest(url: url)
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let session = session
        // task-owner: one event stream per watched card, cancelled by watch/stop.
        streams[tag] = Task { [weak self] in
            do {
                let (bytes, response) = try await session.bytes(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                    // An older opener: no live state; a click still opens the build.
                    await self?.streamEnded(tag, state: nil)
                    return
                }
                for try await line in bytes.lines {
                    guard line.hasPrefix("data:"), let state = Self.state(fromEvent: String(line.dropFirst(5))) else { continue }
                    await self?.apply(state, tag: tag)
                }
            } catch is CancellationError {
                return
            } catch let error as URLError where error.code == .cancelled {
                return
            } catch {
                Self.log.notice("dev build stream for \(tag, privacy: .public) ended: \(error.localizedDescription, privacy: .public)")
            }
            await self?.streamEnded(tag, state: nil)
        }
    }

    private func streamEnded(_ tag: String, state: HomeActionCardState?) {
        streams[tag] = nil
        if let state { apply(state, tag: tag) }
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
            state.detail = CmuxStrings.actionCardUnavailable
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
        opened.insert(tag)
        if streams[tag] == nil { startStream(tag) }
        if states[tag]?.isBusy != true {
            states[tag] = HomeActionCardState(phase: .opening)
            onChange?()
        }
        var request = URLRequest(url: base.appendingPathComponent("_cmux-hq/builds/\(tag)/open"))
        request.httpMethod = "POST"
        request.setValue("open-build", forHTTPHeaderField: "X-Cmux-Hq-Control")
        let session = session
        // task-owner: one open request per click; it ends with its response.
        Task { [weak self] in
            do {
                let (_, response) = try await session.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                await self?.openAnswered(tag, status: status, link: link)
            } catch {
                await self?.openFailed(tag, reason: CmuxStrings.actionCardNoOpener)
            }
        }
    }

    private func openAnswered(_ tag: String, status: Int, link: URL) {
        switch status {
        case 200..<300:
            break // the stream reports the rest (downloading, then ready)
        case 404 where streams[tag] == nil:
            // An opener without the card routes: its own page opens the build, as the link always did.
            NSWorkspace.shared.open(link)
            apply(HomeActionCardState(phase: .unknown), tag: tag)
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
