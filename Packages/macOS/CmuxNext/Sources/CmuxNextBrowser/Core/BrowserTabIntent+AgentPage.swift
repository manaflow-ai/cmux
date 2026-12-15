/// A page an agent drives never changes what the person sees (Leo 2026-12-10: "randomly, a white new tab in our
/// built in browwser sometimes opens", "it also sometimes goes and steals focus?", "im seeing some workspaces come in
/// or out of existence"). Its requests run outside any action run, so nothing else stops them taking the view: a
/// Shift-click or `window.open` made a new workspace in a new window, shown and selected (and an empty one when the
/// page closed before its tab was made); `target=_blank` selected and focused a new tab; a sized popup showed a panel
/// over the person's window; `window.focus()` and an extension's activation selected the page's tab.
public extension BrowserTabIntent {
    /// What this request becomes when an agent drives the page that sent it: every new page opens unselected next to
    /// its opener (the child keeps `window.opener`), never in a new window or workspace, a popup panel or the person's
    /// link placement; an activation selects nothing (nil: dropped). Other requests are unchanged.
    var fromAgentDrivenPage: BrowserTabIntent? {
        switch self {
        case .openURL(let url, _): .openURL(url, .backgroundTab)
        case .adoptTab(let child, _): .adoptTab(child, .backgroundTab)
        case .openPopup(let child, _): .adoptTab(child, .backgroundTab)
        case .activate: nil
        default: self
        }
    }
}
