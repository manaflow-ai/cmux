import CmuxNextControl
import CmuxNextRemoteLayerPane
import Foundation

/// The control socket's any-content pane methods (``RemoteLayerControlMethods``): the App names callers, opens tabs.
extension AppControl {
    func registerRemoteLayerMethods(_ services: AppServices) {
        guard let tabs = services.pages.provider(.remoteLayer) as? RemoteLayerPageService else { return }
        service?.router.register(RemoteLayerControlMethods.make(tabs.panes, appBundle: Bundle.main.bundleURL, caller: { [server = service?.server] call in
            server?.callerProcess(call.connection)
        }, target: { [weak services, weak tabs] params in
            services.flatMap { tabs?.target(params, services: $0) }
        }, open: { [weak services, weak tabs] params, source in
            services.flatMap { tabs?.open(params, source: source, services: $0) } ?? ["error": "cmux is closing"]
        }))
    }
}
