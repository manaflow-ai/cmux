#if canImport(CmuxMobileLinkFFI)
import CmuxEgress
import CmuxMobileLinkFFI
import Foundation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "relay-cache-server")

/// Where the phone reads its sealed session cache (RFD 0142 R2): the cmux service, or one of
/// our own hosts running the same cache nearer the person (cmux-platform `src/session-cache`).
/// Leo, 2026-11-30: "like the server can serve the cache instead of relying on the mac/phone
/// to do that".
///
/// Off unless `relayCacheServer` holds an `https://` origin (empty by default), and used only
/// with relay catch-up on (``RelayCatchUp/enabled(_:)``). With it set, three pings to each side
/// run once per ``remeasureAfter``; Rust (`relayCacheRoute`) picks the host only when it is
/// measurably faster, and a failed read on the host goes to the service for the rest of that
/// window. The Mac must publish to the same host (`LINK_RELAY_CACHE_URL`).
actor RelayCacheServer {
    static let shared = RelayCacheServer()

    /// The override origin, e.g. `https://session-cache-15-204-46-6.sslip.io`. Empty: off.
    nonisolated static let overrideKey = "cmuxMobile.settings.relayCacheServer"
    /// How long one measurement stands.
    static let remeasureAfter: Duration = .seconds(600)
    static let pings = 3
    static let pingTimeout: TimeInterval = 1.5

    private var chosen: (origin: URL, own: Bool, at: ContinuousClock.Instant)?
    private let session = CmuxEgress.session(site: "CmuxMobileLive.RelayCacheServer")

    /// The override origin, when set to a usable `https://` URL and relay catch-up is on.
    nonisolated static func override(_ defaults: UserDefaults = .standard) -> URL? {
        guard RelayCatchUp.enabled(defaults),
              let text = defaults.string(forKey: overrideKey)?.trimmingCharacters(in: .whitespaces), !text.isEmpty,
              let url = URL(string: text), url.scheme == "https", url.host != nil
        else { return nil }
        return url
    }

    /// The origin to read the cache from: `service` unless the override is set and faster.
    func origin(service: URL) async -> URL {
        guard let own = Self.override() else { return service }
        if let chosen, chosen.at.duration(to: .now) < Self.remeasureAfter,
           chosen.origin == own || chosen.origin == service {
            return chosen.origin
        }
        async let ownMs = times(own.appending(path: "v1/relay-cache/ping"))
        async let serviceMs = times(service.appending(path: "v1/health"))
        let (o, s) = await (ownMs, serviceMs)
        let route = relayCacheRoute(ownMs: o, serviceMs: s)
        let origin = route == .own ? own : service
        log.info("relay cache route \(route == .own ? "own" : "service", privacy: .public) own=\(o.description, privacy: .public) service=\(s.description, privacy: .public)")
        chosen = (origin, route == .own, .now)
        return origin
    }

    /// A read on the override host failed: use the service until the next measurement.
    func ownFailed(service: URL) {
        guard chosen?.own == true else { return }
        log.info("relay cache host failed; the service until the next measurement")
        chosen = (service, false, .now)
    }

    /// Round trips of ``pings`` sequential GETs to `url` in ms; a failure counts as -1.
    private func times(_ url: URL) async -> [Double] {
        var out: [Double] = []
        for _ in 0..<Self.pings {
            var request = URLRequest(url: url)
            request.timeoutInterval = Self.pingTimeout
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let start = ContinuousClock.now
            do {
                let (_, response) = try await session.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let elapsed = start.duration(to: .now)
                let ms = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
                out.append((200..<300).contains(status) ? ms : -1)
            } catch {
                out.append(-1)
            }
        }
        return out
    }
}
#endif
