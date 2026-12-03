/// A page card that follows whether it is on screen: its page went out of its window or hid (another tab of the
/// pane, a hidden pane), or came back. The notice stops its time while parked (``BrowserNoticeView``).
@MainActor
protocol PageOverlayPresence: AnyObject {
    func pageOverlayOnScreenChanged(_ onScreen: Bool)
}
