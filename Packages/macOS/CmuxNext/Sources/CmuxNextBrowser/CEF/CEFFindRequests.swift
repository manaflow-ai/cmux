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

extension CEFTab {
    public func find(_ text: String, direction: BrowserFindDirection, caseSensitive: Bool) async -> BrowserFindResult {
        guard !text.isEmpty else { clearFind(); return .none }
        guard let browserID, let shim = runtime.shim else { return .none }
        let answer: CEFFindRequests.Answer = await withCheckedContinuation { continuation in
            let findID = findRequests.begin(continuation)
            shim.find(browserID, findID, text, direction == .forward ? 1 : 0, caseSensitive ? 1 : 0, 1)
        }
        if !Task.isCancelled, answer.result.matchFound, self.browserID == browserID, host.visibleTab === self {
            await revealFindMatch(answer.selection)
        }
        return answer.result
    }

    public func clearFind() {
        findRequests.cancel()
        browserID.map { runtime.shim?.stopFinding($0, 1) }
    }

    /// CEF 159 passes false for Chromium's new scroll_to_match argument (upstream CEF #4372).
    /// Use Blink's active rectangle until the runtime includes 32b9e35585. Only numeric deltas
    /// cross into the isolated world, never the query or an approximation of the match order.
    private func revealFindMatch(_ match: CGRect) async {
        let view = host.hostView
        let viewport = view.bounds
        guard !match.isEmpty, !viewport.isEmpty else { return }
        // Chromium reports top-left viewport coordinates in DIPs. AppKit's bars are bottom-left.
        let local = CGRect(x: match.minX, y: viewport.maxY - match.maxY, width: match.width, height: match.height)
        let covered = view.roundedOcclusions.contains { $0.rect.intersects(local) }
        let horizontal = match.minX < 0 || match.maxX > viewport.width
        let vertical = match.minY < 0 || match.maxY > viewport.height || covered
        guard horizontal || vertical else { return }
        let dx = horizontal ? (match.midX - viewport.midX) / state.zoom : 0
        let dy = vertical ? (match.midY - viewport.midY) / state.zoom : 0
        let script = "window.scrollBy({left:\(dx),top:\(dy),behavior:'instant'})"
        _ = try? await evaluate(script, world: .isolated, gesture: .cmux)
    }
}
