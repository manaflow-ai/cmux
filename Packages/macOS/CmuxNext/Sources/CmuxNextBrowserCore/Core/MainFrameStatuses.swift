import Foundation
public import WebKit

/// The HTTP status of a tab's last main-frame response per URL
/// (`WebKitTab.mainFrameStatuses`), so a page restored from the back-forward
/// cache, which gets no new response, still has one. Automation reports it
/// as `Response.status()`.
@MainActor
public final class MainFrameStatuses {
    private struct Entry {
        var code: Int
        var generation: UInt64
    }

    private let maxEntries: Int
    private var statuses: [URL: Entry] = [:]
    private var inbox: [(url: URL, generation: UInt64)] = []
    private var outbox: [(url: URL, generation: UInt64)] = []
    private var nextGeneration: UInt64 = 0

    public init() {
        self.maxEntries = 64
    }

    init(maxEntries: Int) {
        self.maxEntries = max(1, maxEntries)
    }

    var count: Int { statuses.count }
    var queuedSlotCount: Int { inbox.count + outbox.count }

    /// Records a response (WKNavigationDelegate); a non-HTTP one clears the
    /// URL's status.
    public func record(_ response: WKNavigationResponse) {
        guard response.isForMainFrame, let url = response.response.url else { return }
        record(url: url, statusCode: (response.response as? HTTPURLResponse)?.statusCode)
    }

    func record(url: URL, statusCode: Int?) {
        guard let statusCode else {
            statuses.removeValue(forKey: url)
            if statuses.isEmpty {
                inbox.removeAll(keepingCapacity: true)
                outbox.removeAll(keepingCapacity: true)
            } else {
                compactIfNeeded()
            }
            return
        }
        if var existing = statuses[url] {
            existing.code = statusCode
            statuses[url] = existing
            return
        }
        while statuses.count >= maxEntries {
            guard let oldest = popOldest() else { break }
            if statuses[oldest.url]?.generation == oldest.generation {
                statuses.removeValue(forKey: oldest.url)
            }
        }
        nextGeneration &+= 1
        statuses[url] = Entry(code: statusCode, generation: nextGeneration)
        inbox.append((url, nextGeneration))
        compactIfNeeded()
    }

    /// The status of the last main-frame response for `url`.
    public func status(for url: URL) -> Int? {
        statuses[url]?.code
    }

    private func popOldest() -> (url: URL, generation: UInt64)? {
        if outbox.isEmpty {
            guard !inbox.isEmpty else { return nil }
            outbox = inbox.reversed()
            inbox.removeAll(keepingCapacity: true)
        }
        return outbox.popLast()
    }

    private func compactIfNeeded() {
        guard inbox.count + outbox.count >= maxEntries * 2 else { return }
        var live: [(url: URL, generation: UInt64)] = []
        live.reserveCapacity(statuses.count)
        for item in outbox.reversed() where statuses[item.url]?.generation == item.generation {
            live.append(item)
        }
        for item in inbox where statuses[item.url]?.generation == item.generation {
            live.append(item)
        }
        inbox = live
        outbox.removeAll(keepingCapacity: true)
    }
}
