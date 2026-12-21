import AppKit

/// The find-in-page request of one Chromium tab. Chromium answers each
/// `cmux_shim_find` with FIND_RESULT events; only the final one answers the
/// caller. A new search, Clear Find or the page ending answers a pending
/// request with `.none`, so a caller never waits forever.
struct CEFFindRequests {
    typealias Answer = (result: BrowserFindResult, selection: CGRect)
    private var continuation: CheckedContinuation<Answer, Never>?
    private var nextID: Int32 = 1

    /// Starts a request (answering any pending one with `.none`) and returns
    /// the find id to pass to Chromium.
    mutating func begin(_ continuation: CheckedContinuation<Answer, Never>) -> Int32 {
        cancel()
        self.continuation = continuation
        defer { nextID += 1 }
        return nextID
    }

    /// A FIND_RESULT event: the final one answers the pending request.
    mutating func result(count: Int, active: Int, isFinal: Bool, selection: CGRect) {
        guard isFinal, let continuation else { return }
        self.continuation = nil
        let result = BrowserFindResult(
            matchFound: count > 0, matchCount: count, currentIndex: count > 0 ? active : nil
        )
        continuation.resume(returning: (result, selection))
    }

    /// Answers a pending request with `.none`.
    mutating func cancel() {
        continuation?.resume(returning: (.none, .zero))
        continuation = nil
    }
}

extension CEFFindRequests {
    /// `tab`'s find (`CEFTab.find`): an empty query clears it. A match Chromium reports outside
    /// the page, or under the find bar, is scrolled into view (`revealScroll`).
    @MainActor static func find(_ text: String, direction: BrowserFindDirection, caseSensitive: Bool, in tab: CEFTab) async -> BrowserFindResult {
        guard !text.isEmpty else { tab.clearFind(); return .none }
        guard let browserID = tab.browserID, let shim = tab.runtime.shim else { return .none }
        let answer: Answer = await withCheckedContinuation { continuation in
            let findID = tab.findRequests.begin(continuation)
            shim.find(browserID, findID, text, direction == .forward ? 1 : 0, caseSensitive ? 1 : 0, 1)
        }
        let view = tab.host.hostView
        // CEF 159 passes false for Chromium's new scroll_to_match argument (upstream CEF #4372): use Blink's active
        // rectangle until the runtime includes 32b9e35585. Only numeric deltas cross into the isolated world.
        if !Task.isCancelled, answer.result.matchFound, tab.browserID == browserID, tab.host.visibleTab === tab,
           let scroll = revealScroll(for: answer.selection, viewport: view.bounds,
                                     occlusions: view.roundedOcclusions.map(\.rect), zoom: tab.state.zoom) {
            _ = try? await tab.evaluate("window.scrollBy({left:\(scroll.dx),top:\(scroll.dy),behavior:'instant'})", world: .isolated, gesture: .cmux)
        }
        return answer.result
    }

    /// The page scroll, in CSS pixels, that centers a find match on the axis where it is out of
    /// view; nil when it already shows. `match` is Chromium's top-left viewport rect in DIPs,
    /// `occlusions` the native bars over the page in the view's bottom-left coordinates.
    static func revealScroll(for match: CGRect, viewport: CGRect, occlusions: [CGRect], zoom: Double) -> CGVector? {
        guard !match.isEmpty, !viewport.isEmpty else { return nil }
        let local = CGRect(x: match.minX, y: viewport.maxY - match.maxY, width: match.width, height: match.height)
        let covered = occlusions.contains { $0.intersects(local) }
        let horizontal = match.minX < 0 || match.maxX > viewport.width
        let vertical = match.minY < 0 || match.maxY > viewport.height || covered
        guard horizontal || vertical else { return nil }
        return CGVector(dx: horizontal ? (match.midX - viewport.midX) / zoom : 0,
                        dy: vertical ? (match.midY - viewport.midY) / zoom : 0)
    }
}
