import AppKit
import CmuxNextCollab
import CmuxNextControl
import CmuxNextPages
import CmuxNextSettings
import CmuxNextRemoteView
import CmuxNextRemoteViewSessions
import Foundation

typealias RemoteViewPageService = CmuxNextRemoteView.RemoteViewPageService

@MainActor
private final class CollabPageTab: InternalPageProvider {
    let host: CollabHost
    var page: InternalPageID { .teamsCollab }
    var title: String { "Teams" }
    var symbol: String { "number" }
    init(host: CollabHost) { self.host = host }
    func makeView(for key: String, in window: WindowController?) -> NSView { host.makeView(for: key) }
    func tabClosed(_ key: String) { host.releaseView(for: key) }
}

/// `remote_view.state` and `remote_view.mode` (every build; `mode` takes only `view`, Hand back):
/// the live Cloud desktop tabs (``RemoteViewTabsControl``, `cloudOnly`). `debug.remote_view` (development
/// builds): every remote view tab, for live checks of the desktop pane (cx-wb5.75), with the same
/// actions plus `open` {url, pane?}, which opens `url` (a `cmux://remote-view` record) in a new tab
/// of `pane`, else the active window's focused pane, else the first window's. Connect stands in
/// for the person's click; control input still comes only from the person's own pane.
/// Registers them here (not an `AppControl` extension: that type is over its god-type budget).
struct RemoteViewDebugMethods {
    let services: AppServices

    @MainActor
    static func collabHost(in services: AppServices) -> CollabHost? { (services.pages.provider(.teamsCollab) as? CollabPageTab)?.host }
    @MainActor
    static func attachCollabSidebar(controller: WindowController) {
        guard let host = collabHost(in: controller.services) else { return }
        controller.sidebar.rows.prependSections = { [weak host] in host?.prependSidebarSections(to: $0) ?? $0 }
        host.attachSidebar(sidebarView: controller.sidebar.container.sidebarView) { [weak controller] in controller?.sidebar.resync() }
    }

    func register(on router: ControlRouter?) {
        // [Collab] isolated opt-in Teams & Collaboration module (off by default; zero traffic when labs.teamsCollab is false).
        let collab = CollabHost(registry: services.registry, callbacks: CollabHostCallbacks(
            settings: { [weak services] in services?.settings },
            cloudAuth: { [services] in services.cloud.auth },
            cloudAPIBaseURL: { [weak services] in guard let c = services?.cloud.configuration, c != .unavailable, !c.apiBaseURL.isFileURL else { return nil }; return c.ownerAPIBaseURL() },
            workspaceCandidates: { [weak services] in guard let s = services else { return [] }; return s.machines.local.store.workspaces.filter { $0.kind != "home" }.map { CollabWorkspaceCandidate(id: $0.id, machineID: MachineRegistry.localID, locality: .local, title: $0.displayName) } + s.machines.remoteDaemons.flatMap { d in d.store.workspaces.filter { $0.kind != "home" }.map { CollabWorkspaceCandidate(id: $0.id, machineID: d.machineID, locality: .remote, title: $0.displayName, remoteHostLabel: s.machines.machineName(d.machineID) ?? d.machineID) } } },
            showPersonalWorkspace: { [weak services] id in guard let s = services else { return }; _ = TopPages.leave(s); if let id { s.windows.active?.showWorkspace(requested: id) } },
            revealRemoteWorkspace: { [weak services] id in guard let s = services, let (w, d) = s.machines.workspace(id: id), !d.isLocal else { return false }; _ = TopPages.leave(s); s.windows.active?.showWorkspace(requested: w.id); return true },
            showCollabPage: { [weak services] in if let s = services { _ = TopPages.show(.page(.teamsCollab), services: s) } },
            leaveTopPage: { [weak services] in if let s = services { _ = TopPages.leave(s) } },
            setSidebarWidth: { [weak services] width in guard let c = services?.windows.active ?? services?.windows.controllers.first else { return nil }; if let width { c.sidebar.container.restore(width: width, presentation: .shown) }; return c.sidebar.model.width }
        ))
        services.pages.register(CollabPageTab(host: collab))
        for controller in services.windows.controllers { Self.attachCollabSidebar(controller: controller) }
        services.palette.sources.extraProviders.append(collab.makePaletteProvider())
        CollabControl.register(on: router, host: collab)
        router?.register(RemoteViewTabsControl.releaseMethods.map { method in
            .async(method) { call in
                var params = call.params
                params["action"] = .string(String(method.dropFirst("remote_view.".count)))
                return await RemoteViewTabsControl.answer(params, cloudOnly: true)
            }
        })
        #if DEBUG
        let services = self.services
        router?.register([
            .async("debug.remote_view") { [weak services] call in
                guard let services else { return .null }
                return await remoteViewDebug(call.params, services: services)
            },
        ])
        #endif
    }
}

#if DEBUG
@MainActor
private func remoteViewDebug(_ params: [String: JSONValue], services: AppServices) async -> JSONValue {
    guard params["action"]?.stringValue == "open" else {
        var answer = await RemoteViewTabsControl.answer(params, cloudOnly: false)
        if case var .object(fields) = answer, fields["tabs"] != nil {
            fields["rd_debug_problem"] = RemoteViewDebugRdHost.problem().map(JSONValue.string) ?? .null
            answer = .object(fields)
        }
        return answer
    }
    guard let url = params["url"]?.stringValue.flatMap(URL.init(string:)), RemoteViewTabRecord.matches(url) else {
        return ["error": "url must be a cmux://remote-view record"]
    }
    let named = params["pane"]?.stringValue.flatMap { key in
        services.windows.controllers.lazy.compactMap { $0.content?.panes.values.first { $0.paneKey == key } }.first
    }
    guard let pane = named ?? services.windows.active?.focusedPane ?? services.windows.controllers.first?.focusedPane else {
        return ["error": "no pane"]
    }
    pane.newBrowserTab(url: url)
    return ["opened": true]
}
#endif
