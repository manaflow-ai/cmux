extension BrowserDownload.Status {
    /// The status word and reason `browser.page.downloads` answers with.
    public var wire: (status: String, reason: String?) {
        switch self {
        case .inProgress: ("in_progress", nil)
        case .finished: ("finished", nil)
        case .failed(let why): ("failed", why)
        case .cancelled: ("cancelled", nil)
        case .blocked(let why): ("blocked", why)
        }
    }
}
