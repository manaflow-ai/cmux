import CmuxNextActions
import CmuxNextControl
import CmuxNextDaemon
import Foundation

extension AppServices {
    /// This build's URL scheme: `cmux` in Release, `cmux-dev` in Debug,
    /// `cmux-dev-<tag>` in tagged builds. Copy Link writes it and
    /// `link.open` opens only it.
    var linkScheme: String {
        if let tag = environment.tag, !tag.isEmpty { return "cmux-dev-\(tag)" }
        return ControlService.isDebugBuild ? "cmux-dev" : "cmux"
    }

    /// `link` as text in this build's scheme; nil when an id does not fit
    /// its kind.
    func linkText(_ link: DeepLink) -> String? {
        link.url(scheme: linkScheme)?.absoluteString
    }
}

extension AppServices {
    /// Copy Workspace Link's text: the workspace's `ws_` resource id.
    /// - Throws: `ActionFailure` when its daemon gives it none; a link is
    ///   never built from a numeric handle.
    func link(workspace: WorkspaceModel) throws -> String {
        try link(workspace.resourceID.map { DeepLink(.workspace($0.rawValue)) })
    }

    /// Copy Pane Link's text: the pane's `pane_` resource id.
    func link(pane: PaneModel) throws -> String {
        try link(pane.resourceID.map { DeepLink(.pane($0.rawValue)) })
    }

    /// Copy Tab Link's text: the tab's `tab_` resource id.
    func link(tab: TabModel) throws -> String {
        try link(tab.snapshot.tabResourceID.map { DeepLink(.tab($0.rawValue)) })
    }

    /// Copy Tab Link's text on an agent tab: its chat's
    /// `cmux://session/<id>` link.
    /// - Throws: `ActionFailure` while the tab is a new chat with no session.
    func link(agentTab key: String) throws -> String {
        guard let session = agentTabs.session(of: key) else { throw ActionFailure(message: RefusalStrings.agentTabHasNoSession) }
        return try link(DeepLink(.session(session, turn: nil)))
    }

    private func link(_ link: DeepLink?) throws -> String {
        guard let text = link.flatMap(linkText) else { throw ActionFailure(message: RefusalStrings.noLinkID) }
        return text
    }
}
