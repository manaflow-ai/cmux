package import AppKit
import QuartzCore

/// One Chromium page a window shows, as a window image paints it: its area (window coordinates), what its page window
/// leaves uncovered, its shape, and how to ask Chromium for its image and its docked DevTools' (nil with none docked).
/// The app lists them (`AppWindowImage.pageSources`); `debug.window_snapshot` and the launch recorder paint them.
package struct ChromiumPageSource {
    package let id: ObjectIdentifier
    package let rect: NSRect
    package let holes: [NSRect]
    package let clip: CGPath?
    package let image: @MainActor () async -> CGImage?
    package let devTools: @MainActor () async -> (area: CGRect, image: CGImage?)?

    package init(id: ObjectIdentifier, rect: NSRect, holes: [NSRect], clip: CGPath?, image: @escaping @MainActor () async -> CGImage?,
                devTools: @escaping @MainActor () async -> (area: CGRect, image: CGImage?)? = { nil }) {
        (self.id, self.rect, self.holes, self.clip, self.image, self.devTools) = (id, rect, holes, clip, image, devTools)
    }
}

/// The latest image of each Chromium page a recorded window shows, for `--record-launch` frames. The recorder's frame
/// is the window server's image of the window, which leaves Chromium's page windows out without the Screen Recording
/// grant (a fleet display worker has none): after a chat's launch image gave way to the live page, every frame showed
/// the chat pane as a plain fill, and launch_shift.py read it as the settled frame (relaunch-shift steps 1addc85b and
/// accc7d5f, 2026-11-29). Leo, 2026-11-28: "first frame is good, second frame ruins it, then the settled frame is the
/// same as the first frame so you shouldnt have torn down during second frame."
///
/// Each frame paints each page's latest image over its area. Requests are asynchronous, one in flight per page and at
/// most ``minimumGap`` apart, so a frame shows a page as of at most one capture ago. A page with no image yet is
/// shown and unpainted: launch_shift.py counts that frame as blind, never as pixels.
@MainActor
package final class PagePictures {
    /// What one frame paints over the window server's image, and how many pages the window showed and painted.
    package struct Frame {
        package let layers: [WindowImageLayer]
        package let shown: Int
        package let painted: Int
    }

    /// Fifteen requests a second per page: Chromium encodes each, and they must not crowd out the launch they measure.
    package static let minimumGap: CFTimeInterval = 1.0 / 15

    private struct Entry {
        var image: CGImage?
        var inFlight = false
        var lastAsk: CFTimeInterval = -.infinity
    }

    private let sources: @MainActor (NSWindow) -> [ChromiumPageSource]
    private var entries: [ObjectIdentifier: Entry] = [:]

    package init(sources: @escaping @MainActor (NSWindow) -> [ChromiumPageSource]) {
        self.sources = sources
    }

    /// This frame's page layers for `window` at host time `now`, asking anew for the pages due a request.
    package func frame(of window: NSWindow, now: CFTimeInterval = CACurrentMediaTime()) -> Frame {
        let shown = sources(window)
        var layers: [WindowImageLayer] = []
        var painted = 0
        for source in shown {
            ask(source, now: now)
            guard let image = entries[source.id]?.image else { continue }
            painted += 1
            layers += WindowImageLayer.chromiumPage(image, source.rect, holes: source.holes, clip: source.clip)
        }
        // A page no longer shown drops its image: shown again, it is asked anew.
        let live = Set(shown.map(\.id))
        entries = entries.filter { live.contains($0.key) }
        return Frame(layers: layers, shown: shown.count, painted: painted)
    }

    private func ask(_ source: ChromiumPageSource, now: CFTimeInterval) {
        var entry = entries[source.id] ?? Entry()
        defer { entries[source.id] = entry }
        guard !entry.inFlight, now - entry.lastAsk >= Self.minimumGap else { return }
        (entry.inFlight, entry.lastAsk) = (true, now)
        let id = source.id, fetch = source.image
        // task-owner: the recorder that owns this (debug only); one per page in flight, ends with Chromium's answer.
        Task { [weak self] in
            let image = await fetch()
            guard let self, var entry = self.entries[id] else { return }
            entry.inFlight = false
            if let image { entry.image = image }
            self.entries[id] = entry
        }
    }
}
