import AppKit
import CmuxNextControl
import CmuxNextRemoteLayerPane
import CmuxNextSettings
import Foundation

/// The control socket's any-content pane methods (`cmux app call METHOD JSON`; PROTOCOL.md, "Opening a pane"):
///
/// - `remoteLayer.open {path?, args?, socket?, sample?, empty?, pane?, focus?}`: a tab showing the helper at `path` (an
///   executable or `.app`, started by cmux), the running helper listening at `socket`, the sample helper a DEV build
///   carries (`sample: true`), or the empty pane (`empty: true`); in `pane`, else the active window's focused pane.
/// - `remoteLayer.state {tab?}`: each pane's state.
/// - `debug.remote_layer {tab?, op}` (DEV builds): `kill` (the crash state), `stop` / `cont` (the not-responding state and
///   its recovery), `start`, and `input {event, ...}` (RemoteLayerPaneView+Debug.swift).
extension AppControl {
    func registerRemoteLayerMethods(_ services: AppServices) {
        let tabs = RemoteLayerPageService(services: services)
        services.pages.register(tabs)
        var methods: [ControlMethod] = [
            .mainActor("remoteLayer.open") { [weak services, weak tabs] call in
                guard let services, let tabs else { return .value(.null) }
                return .value(JSONValue(foundation: tabs.open(call.params.mapValues(\.foundationObject), services: services)) ?? .null)
            },
            .mainActor("remoteLayer.state") { [weak tabs] call in
                .value(JSONValue(foundation: tabs?.state(tab: call.params["tab"]?.stringValue) ?? [:]) ?? .null)
            },
        ]
        #if DEBUG
        methods.append(.mainActor("debug.remote_layer") { [weak tabs] call in
            .value(JSONValue(foundation: tabs?.debug(call.params.mapValues(\.foundationObject)) ?? [:]) ?? .null)
        })
        #endif
        service?.router.register(methods)
    }
}
