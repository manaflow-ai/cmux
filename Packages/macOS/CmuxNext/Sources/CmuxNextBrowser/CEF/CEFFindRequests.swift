import Foundation

/// The find-in-page request state of one Chromium tab.
///
/// Chromium assigns a monotonically increasing identifier to each `CefBrowserHost::Find`
/// call and reports it in `OnFindResult` (`identifier`). When a newer search supersedes an
/// in-flight one:
/// - Any result whose identifier was already seen before the new search began is discarded.
/// - If an earlier request had not emitted any event yet and its final update arrives before
///   the newer request's, the newer request's final update still flows through `onResult`
///   while the search remains active, preventing the find bar from getting stuck on a stale count.
/// - Clearing find or closing the tab cancels any pending continuation and drops all late results.
struct CEFFindRequests {
    var onResult: ((BrowserFindResult) -> Void)?

    private var continuation: CheckedContinuation<BrowserFindResult, Never>?
    private var nextID: Int32 = 1
    private var isActive = false
    private var seenIdentifier: Int32 = 0
    private var floorIdentifier: Int32 = 0

    /// Starts a request (answering any pending one with `.none`) and returns
    /// the find id to pass to Chromium.
    mutating func begin(_ continuation: CheckedContinuation<BrowserFindResult, Never>) -> Int32 {
        floorIdentifier = max(floorIdentifier, seenIdentifier)
        self.continuation?.resume(returning: .none)
        self.continuation = continuation
        isActive = true
        defer { nextID += 1 }
        return nextID
    }

    /// A FIND_RESULT event: final updates for the active search answer the pending
    /// continuation or update `onResult` if an earlier request's final update already raced ahead.
    mutating func result(identifier: Int32 = 0, count: Int, active: Int, isFinal: Bool) {
        guard isActive else { return }
        if identifier > 0 {
            guard identifier > floorIdentifier else { return }
            seenIdentifier = max(seenIdentifier, identifier)
        }
        guard isFinal else { return }
        if identifier > 0 { floorIdentifier = max(floorIdentifier, identifier) }
        let found = BrowserFindResult(
            matchFound: count > 0, matchCount: count, currentIndex: count > 0 ? active : nil
        )
        if let continuation {
            self.continuation = nil
            continuation.resume(returning: found)
        } else {
            onResult?(found)
        }
    }

    /// Answers a pending request with `.none` and ignores any late results from superseded searches.
    mutating func cancel() {
        isActive = false
        floorIdentifier = max(floorIdentifier, seenIdentifier)
        continuation?.resume(returning: .none)
        continuation = nil
    }
}
