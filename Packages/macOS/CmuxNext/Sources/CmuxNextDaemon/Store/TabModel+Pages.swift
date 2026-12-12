/// What an app tab or a page tab shows (moved out of TabModel.swift, which is past its line budget).
extension TabModel {
    /// The app an app tab shows (a frontend tab of an app workspace, `app-screens-v1`).
    public var appTab: AppTabRef? {
        kind == .browser ? app : nil
    }

    /// The page id of a page tab (a conversation tab with a page source, `page-tabs-v1`: the
    /// App Store, Settings); nil for every other tab.
    public var page: String? {
        kind == .conversation ? conversation?.page : nil
    }

    /// Home's docked chat page tab (`WorkspaceModel.homeDockPage`), where a Chief's turns post.
    public var isHomeDockPage: Bool { page == WorkspaceModel.homeDockPage }

    /// What a page tab shows (`page-tab-route-v1`); nil for none or any other tab.
    public var pageRoute: String? {
        kind == .conversation ? conversation?.route : nil
    }
}
