package import CmuxNextBrowserCore
package import CmuxNextSettings

/// The latest wakes of hibernated pages (`debug.surfaces` `wakes`, scripts/cmux-next/bench_hibernation.py):
/// from the `restore` effect to the page being back (`mounted_ms`) and to its load ending
<<<<<<< Updated upstream
/// (`loaded_ms`, nil while it loads or when it did not end within 15 s), whether the page kept a
/// snapshot (for previews; the pane shows the page background until the page paints), and whether
/// the tab was shown when it came back (a neighbor or a hover wakes it hidden).
=======
/// (`loaded_ms`, nil while it loads or when it did not end within 15 s), whether a snapshot
/// covered the pane meanwhile, when the pane got that last frame's decoded pixels (`picture_ms`,
/// drawn in the next frame; nil when the placeholder never showed one: no snapshot kept, a wake
/// while hidden, or the page was back before the picture decoded), and whether the tab was shown
/// when it came back (a neighbor or a hover wakes it hidden).
>>>>>>> Stashed changes
package nonisolated struct HibernationWakes {
    package nonisolated struct Wake: Equatable {
        package let tab: String
        package let engine: BrowserEngineKind
        package let snapshot: Bool
        package var pictureMs: Int?
        package var mountedMs: Int?
        package var loadedMs: Int?
        package var visible = false
    }

    /// Wakes kept, newest last.
    package static let limit = 32
    package private(set) var records: [Wake] = []
    private var started: [String: (at: ContinuousClock.Instant, engine: BrowserEngineKind, snapshot: Bool)] = [:]
    /// When each hibernated page's placeholder last got its picture, until that page's wake ends or it is forgotten.
    private var pictures: [String: ContinuousClock.Instant] = [:]

    package init() {}

    package mutating func start(_ key: String, engine: BrowserEngineKind, snapshot: Bool, at now: ContinuousClock.Instant = .now) {
        started[key] = (now, engine, snapshot)
    }

    /// The pane showing hibernated page `key` got its last frame's pixels. The pane takes the
    /// placeholder in the turn the wake starts, so a picture from just before `start` counts as 0.
    package mutating func pictureShown(_ key: String, at now: ContinuousClock.Instant = .now) {
        pictures[key] = now
    }

    package mutating func mounted(_ key: String, visible: Bool, at now: ContinuousClock.Instant = .now) {
        let picture = pictures.removeValue(forKey: key)
        guard let start = started[key] else { return }
        records.append(Wake(tab: key, engine: start.engine, snapshot: start.snapshot,
                            pictureMs: picture.map { max(0, Self.milliseconds($0 - start.at)) },
                            mountedMs: Self.milliseconds(now - start.at), visible: visible))
        if records.count > Self.limit { records.removeFirst(records.count - Self.limit) }
    }

    /// The woken page's load ended (`ended`), or did not in time.
    package mutating func loaded(_ key: String, ended: Bool, at now: ContinuousClock.Instant = .now) {
        guard let start = started.removeValue(forKey: key), ended,
              let index = records.lastIndex(where: { $0.tab == key }), records[index].loadedMs == nil else { return }
        records[index].loadedMs = Self.milliseconds(now - start.at)
    }

    package mutating func forget(_ key: String) {
        started[key] = nil
        pictures[key] = nil
    }

    package var json: JSONValue {
        .array(records.map { wake -> JSONValue in
            [
                "tab": .string(wake.tab), "engine": .string(wake.engine == .cef ? "chromium" : "webkit"),
                "snapshot": .bool(wake.snapshot), "visible": .bool(wake.visible),
                "picture_ms": wake.pictureMs.map { JSONValue($0) } ?? .null,
                "mounted_ms": wake.mountedMs.map { JSONValue($0) } ?? .null, "loaded_ms": wake.loadedMs.map { JSONValue($0) } ?? .null,
            ]
        })
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        Int(duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000)
    }
}
