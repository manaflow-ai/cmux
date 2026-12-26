public import CmuxNextCompat

public typealias CEFUnavailableReason = CmuxNextCompat.CEFUnavailableReason

extension CEFUnavailableReason {
    /// The notice of a Chromium tab that waits instead of loading (``keepsChromiumTabsOutOfWebKit``): why, in the
    /// person's words, and what loads it.
    public var waitingNotice: String { self == .profileInUse ? Strings.cefWaitsProfileInUse : Strings.cefWaitsStartFailed }

    /// Why Chromium cannot open a tab while another copy holds the profile (``profileInUse``), also the notice of a new
    /// tab that opened in the other engine instead.
    public static var profileInUseMessage: String { Strings.cefProfileInUse }
}
