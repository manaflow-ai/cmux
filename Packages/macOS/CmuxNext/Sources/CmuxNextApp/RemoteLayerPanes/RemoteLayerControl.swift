import CmuxNextControl
import CmuxNextRemoteLayerPane
import Foundation

/// The control socket's any-content pane methods (``RemoteLayerControlMethods``): the App names callers, opens tabs.
enum RemoteLayerControl {
    @MainActor
    static func methods(_ services: AppServices, server: ControlSocketServer?) -> [ControlMethod] {
        guard let tabs = services.pages.provider(.remoteLayer) as? RemoteLayerPageService else { return [] }
        tabs.panes.controlReady(presence: services.feed.presence)
        tabs.startWithApp(services)
        return RemoteLayerControlMethods.make(tabs.panes, appBundle: Bundle.main.bundleURL, helpersFolder: RemoteLayerPanes.helpersFolder(), caller: { [server] call in
            server?.callerProcess(call.connection)
        }, hasPane: { [weak services, weak tabs] pane in
            services.flatMap { tabs?.has(pane, $0) } ?? true
        }, openWindow: { [weak services, weak tabs] source, focus, once in
            guard let services, let tabs else { return ["error": "cmux is closing"] }
            return await HelperWindows.open(source, focus: focus, once: once, page: tabs, services: services)
        }, open: { [weak services, weak tabs] params, source in
            services.flatMap { tabs?.open(params, source: source, services: $0) } ?? ["error": "cmux is closing"]
        })
    }
}
