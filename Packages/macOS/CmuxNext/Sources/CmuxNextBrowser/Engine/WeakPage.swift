/// A page reference that does not keep the page alive.
public struct WeakPage {
    public weak var page: (any BrowserTab)?

    public init(page: (any BrowserTab)?) {
        self.page = page
    }
}
