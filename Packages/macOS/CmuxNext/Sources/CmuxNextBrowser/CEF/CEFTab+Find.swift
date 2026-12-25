import Foundation

extension CEFTab {
    public var onFindResult: ((BrowserFindResult) -> Void)? {
        get { findRequests.onResult }
        set { findRequests.onResult = newValue }
    }

    public func find(_ text: String, direction: BrowserFindDirection, caseSensitive: Bool) async -> BrowserFindResult {
        await find(text, direction: direction, caseSensitive: caseSensitive, findNext: true)
    }

    public func find(_ text: String, direction: BrowserFindDirection, caseSensitive: Bool, findNext: Bool) async -> BrowserFindResult {
        guard !text.isEmpty else {
            clearFind()
            return .none
        }
        guard let browserID, let shim = runtime.shim else { return .none }
        return await withCheckedContinuation { continuation in
            let findID = findRequests.begin(continuation)
            shim.find(browserID, findID, text, direction == .forward ? 1 : 0, caseSensitive ? 1 : 0, findNext ? 1 : 0)
        }
    }

    public func clearFind() {
        findRequests.cancel()
        browserID.map { runtime.shim?.stopFinding($0, 1) }
    }
}
