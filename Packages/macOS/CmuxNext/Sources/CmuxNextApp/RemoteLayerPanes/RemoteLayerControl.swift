import CmuxNextControl
import CmuxNextRemoteLayerPane
import Foundation

/// The control socket's any-content pane methods (``RemoteLayerControlMethods``): the App names callers, opens tabs.
enum RemoteLayerControl {
    @MainActor
    static func methods(_ services: AppServices, server: ControlSocketServer?) -> [ControlMethod] {
        guard let tabs = services.pages.provider(.remoteLayer) as? RemoteLayerPageService else { return [] }
        tabs.panes.controlReady(presence: services.feed.presence)
        return RemoteLayerControlMethods.make(tabs.panes, appBundle: Bundle.main.bundleURL, helpersFolder: RemoteLayerPanes.helpersFolder(), caller: { [server] call in
            server?.callerProcess(call.connection)
        }, target: { [weak services, weak tabs] params in
            services.flatMap { tabs?.target(params, services: $0) }
        }, open: { [weak services, weak tabs] params, source in
            services.flatMap { tabs?.open(params, source: source, services: $0) } ?? ["error": "cmux is closing"]
        })
    }
}
