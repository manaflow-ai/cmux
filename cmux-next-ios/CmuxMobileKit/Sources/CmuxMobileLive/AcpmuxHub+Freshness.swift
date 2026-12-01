import CmuxMobileTransport
import Foundation
import OSLog
#if canImport(CmuxMobileLinkFFI)
import CmuxMobileLinkFFI
#endif

private let log = Logger(subsystem: "dev.cmux.mobile", category: "freshness")

/// Each surface on screen shows the Mac's current state without a manual refresh (Leo,
/// 2026-11-30: "just because you have a link, the ui should probably update intelligently";
/// "Can these be safely and quickly self-updating").
///
/// The Mac's host pushes each shown surface's store version on the `surface-versions` channel
/// (cmux-mobile-host `surface_versions.rs`). Every rule lives in Rust
/// (`cmux_mobile_link::surface_freshness`, through `SurfaceFreshness`): a version ahead of the copy
/// on an open chat re-attaches it from its last record (``AcpmuxSessionSource/refill()``), one at
/// a time; the list follows from its cursor (``AcpmuxHub/followList(timeout:)``). What each read
/// applied goes back as the version read with that content (an attach reply's `lastSeq`, a live
/// record's `seq`, the list cursor), so a repeated push changes nothing.
///
/// Off unless ``flagKey`` is on (until Leo tries it on his phone).
extension AcpmuxHub {
    /// The flag: `defaults write <app> cmuxMobile.settings.surfaceFreshness -bool YES`.
    public nonisolated static let surfaceFreshnessKey = "cmuxMobile.settings.surfaceFreshness"
    /// The host service.
    nonisolated static let surfaceVersionsService = "surface-versions"

    /// The chat `sessionID`'s copy is at least `seq` (an attach applied, a live record came).
    func chatCaughtUp(_ sessionID: String, through seq: Int) {
        #if canImport(CmuxMobileLinkFFI)
        guard let freshness, let epoch = listCursor.position?.epoch, seq > 0 else { return }
        let step = freshness.applied(key: "c:" + sessionID, epoch: epoch, seq: UInt64(seq), nowMs: Self.nowMs())
        if let step { perform(step) }
        #endif
    }

    nonisolated static func nowMs() -> UInt64 { UInt64(max(0, Date().timeIntervalSince1970 * 1000)) }

    /// Open chats a chat view reads now, and the list: what this phone has on screen.
    func freshnessOnScreen() -> [String] {
        var keys = ["l"]
        var seen = Set<String>()
        for source in liveSources where source.isShown && seen.insert(source.sessionID).inserted {
            keys.append("c:" + source.sessionID)
        }
        return keys
    }

    /// Chats by most recent activity (the list's `updatedAt`), newest first.
    func chatsByRecency() -> [String] {
        sessions.values.sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }.map(\.id)
    }

    #if canImport(CmuxMobileLinkFFI)
    /// Does what the freshness asks for one surface.
    func perform(_ step: FreshnessStep) {
        guard let freshness else { return }
        // Without the list's epoch (an acpmux that cannot follow its list) no copy can be numbered,
        // so nothing is read on a version's word: the hub's own watch keeps the chats as before.
        guard listCursor.position != nil else { return freshness.fetchFailed(key: step.key) }
        if step.key == "l" {
            Task { [weak self] in
                guard let self else { return }
                do {
                    _ = try await self.followList(timeout: .seconds(20))
                    guard let position = self.listCursor.position else { return freshness.fetchFailed(key: "l") }
                    if let next = freshness.applied(key: "l", epoch: position.epoch, seq: position.seq, nowMs: Self.nowMs()) {
                        self.perform(next)
                    }
                } catch {
                    freshness.fetchFailed(key: "l")
                }
            }
            return
        }
        guard step.key.hasPrefix("c:") else { return }
        let sessionID = String(step.key.dropFirst(2))
        // The version and the chat's own records travel on different channels: a push may come
        // just before the live record it numbers. The chat is read again only when its own
        // stream has not caught it up within ``freshnessGrace``.
        Task { [weak self] in
            try? await Task.sleep(for: Self.freshnessGrace)
            guard let self, self.freshness === freshness else { return }
            if case .live = freshness.state(key: step.key, linkUp: true) { return }
            let sources = self.liveSources(of: sessionID)
            guard !sources.isEmpty else { return freshness.fetchFailed(key: step.key) }
            log.info("freshness: \(sessionID, privacy: .public) is behind the Mac, reading from its last record")
            for source in sources { source.refill() }
        }
    }

    /// How long a chat's own stream has to catch up a version before the chat is read again.
    nonisolated static let freshnessGrace: Duration = .milliseconds(1500)

    /// Reads `surface-versions` on `link` until the channel or the link closes. Sends the focus
    /// again whenever the on-screen chats change.
    public func readSurfaceVersions(on link: any MacLink) async {
        guard UserDefaults.standard.bool(forKey: Self.surfaceFreshnessKey) else { return }
        let freshness = SurfaceFreshness()
        self.freshness = freshness
        defer {
            freshness.linkDown()
            if self.freshness === freshness { self.freshness = nil }
        }
        let shown = freshnessOnScreen()
        for key in shown { _ = freshness.setOnScreen(key: key, on: true, nowMs: Self.nowMs()) }
        do {
            let focus = surfaceFreshnessFocusMessage(onScreen: shown, pinned: [])
            let channel = try await link.openChannel(service: Self.surfaceVersionsService, argsJSON: focus)
            let watcher = Task { [weak self] in
                var shown = shown
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard let self, !Task.isCancelled else { return }
                    let next = self.freshnessOnScreen()
                    guard next != shown else { continue }
                    let now = Self.nowMs()
                    for key in Set(shown).subtracting(next) { _ = freshness.setOnScreen(key: key, on: false, nowMs: now) }
                    for key in Set(next).subtracting(shown) {
                        if let step = freshness.setOnScreen(key: key, on: true, nowMs: now) { self.perform(step) }
                    }
                    shown = next
                    try? await channel.send(Data(surfaceFreshnessFocusMessage(onScreen: next, pinned: []).utf8))
                }
            }
            defer { watcher.cancel() }
            while let message = try await channel.receive() {
                let steps = freshness.macSaid(message: String(decoding: message, as: UTF8.self), nowMs: Self.nowMs())
                for step in steps { perform(step) }
            }
            if let closed = channel.closedBy, closed.code != "eof" {
                log.info("surface-versions closed: \(closed.code, privacy: .public)")
            }
        } catch {
            log.error("surface-versions channel: \(String(describing: error), privacy: .public)")
        }
    }
    #endif
}
