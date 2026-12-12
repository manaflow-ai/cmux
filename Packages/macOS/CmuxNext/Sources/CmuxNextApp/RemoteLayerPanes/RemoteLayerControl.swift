import CmuxNextControl
import CmuxNextSettings

/// The control socket's any-content pane methods: `remoteLayer.open`, `remoteLayer.state`, and in DEV builds
/// `debug.remote_layer` (Packages/Shared/CmuxRemoteLayerKit/PROTOCOL.md, "Opening a pane").
extension AppControl {
    func registerRemoteLayerMethods(_ services: AppServices) {
        guard let tabs = services.pages.provider(.remoteLayer) as? RemoteLayerPageService else { return }
        var methods: [ControlMethod] = [
            .mainActor("remoteLayer.open") { [weak services, weak tabs] call in
                guard let services, let tabs else { return .value(.null) }
                return .value(JSONValue(foundation: tabs.open(call.params.mapValues(\.foundationObject), services: services)) ?? .null)
            },
            .mainActor("remoteLayer.state") { [weak tabs] call in
                .value(JSONValue(foundation: tabs?.panes.state(tab: call.params["tab"]?.stringValue) ?? [:]) ?? .null)
            },
        ]
        #if DEBUG
        methods.append(.mainActor("debug.remote_layer") { [weak tabs] call in
            .value(JSONValue(foundation: tabs?.panes.debug(call.params.mapValues(\.foundationObject)) ?? [:]) ?? .null)
        })
        #endif
        service?.router.register(methods)
    }
}
