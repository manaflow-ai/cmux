/// A live browser page's marks on its tab item.
extension TabItem {
    /// `audio`: its sound (cx-d0d.24); `unresponsive`: its renderer stopped answering, which its hover
    /// card says first (CMUX-2256); `answering`/`answeredUnseen`: its AI chat site answers, which shows
    /// the working mark, or ended an answer while the page was hidden, which shows the unread dot
    /// until the page shows (CMUX-2267). A mark the tab already shows (a loading spinner) stays.
    public mutating func applyPage(audio: TabAudio?, unresponsive: Bool, answering: Bool, answeredUnseen: Bool) {
        (self.audio, hover.unresponsive, hover.answering) = (audio, unresponsive, answering)
        if answering, indicator == .idle { indicator = .working(progress: nil) }
        if answeredUnseen { isUnread = true }
    }
}
