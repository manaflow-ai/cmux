public import CmuxNextIcons

/// A Cloud tab (chat or terminal) marks where it runs with a small cloud in the trailing badge slot (Austin 2026-11-22,
/// cmux#51000: "we can show the cloud icon in the tab tho for sure (this is something we need to show)"), never the leased
/// machine's name, which says nothing to the person ("lease-lease…", #45952), and never a glyph in or beside the
/// leading slot, which is for state only (Leo 2026-11-22, #50106). The badge's text still names it to VoiceOver
/// ("on Cloud"), and its color stays the machine's pick (`machineName`).
extension TabItem {
    /// Badges the tab with the machine it runs on: a computer glyph colored by `name`, its text naming it in the hover
    /// card and to VoiceOver (a truncated "macbook-" read as a stray label, cmux#76980), or the cloud for a `cloud` tab
    /// (a chat or terminal on a Cloud machine). A nil `badge` (this Mac) draws none.
    public mutating func setMachineBadge(_ badge: String?, name: String?, cloud: Bool) {
        (machineBadge, machineName, machineBadgeIcon) = (badge, name, badge == nil ? nil : .machineRemote)
        guard cloud, badge != nil else { return }
        setCloudChatBadge(name: name)
    }

    /// Badges a browser tab with the machine whose localhost it sees (`text`, its hover `help`): the Mac glyph for this
    /// Mac, else the computer (cmux#76980); `name` colors it.
    public mutating func setBrowserMachineBadge(_ text: String, help: String?, name: String?, thisMac: Bool) {
        (machineBadge, machineBadgeHelp, machineName, machineBadgeIcon) = (text, help, name, thisMac ? .machineLocal : .machineRemote)
    }

    /// Badges a tab of this Mac that is a Cloud chat (cmux#51000): one whose Send is starting it, whose start
    /// failed, or that shows the started chat in place (`CloudFrontedChats`). `name`: the Cloud machine's color
    /// pick, once it has one.
    public mutating func setCloudChatBadge(name: String?) {
        (machineBadge, machineName, machineBadgeIcon) = (Strings.cloudMachineBadge, name, .cloud)
    }

    /// Badges a tab that shows a Cloud machine from this Mac (its desktop) with the cloud, as a Cloud chat's
    /// tab, unless it already names a machine (https://github.com/manaflow-ai/cmux/issues/66910: the word
    /// "Cloud" read as a stray label). The text still names it to VoiceOver.
    public mutating func setCloudBadgeIfUnbadged() {
        guard machineBadge?.isEmpty ?? true else { return }
        (machineBadge, machineBadgeIcon) = (Strings.cloudMachineBadge, .cloud)
    }
}
