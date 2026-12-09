import CmuxAndroidEmulator
import CmuxAndroidEmulatorUI
import CmuxControlSocket
import CoreGraphics
import Foundation

/// `android.*` v2 socket methods: let agents open, inspect and drive Android Emulator panes.
///
/// Every method runs on the async socket-worker lane. Panel lookup hops to the main actor
/// once; device I/O (gRPC, adb) is awaited off the main thread so slow calls such as
/// `android.ui` never block the UI.
extension TerminalController {
    nonisolated static let androidEmulatorMethods: Set<String> = [
        "android.list",
        "android.open",
        "android.context",
        "android.tap",
        "android.long_press",
        "android.swipe",
        "android.type",
        "android.key",
        "android.screenshot",
        "android.ui",
        "android.foreground",
        "android.install",
        "android.stop",
    ]

    private struct AndroidEmulatorTarget: @unchecked Sendable {
        let panel: AndroidEmulatorPanel
        let surfaceID: UUID
    }

    private enum AndroidEmulatorTargetFailure: Error {
        case notFound
        case notAndroid
        case ambiguous(Int)
    }

    nonisolated func androidEmulatorSocketResponseAsync(_ request: ControlRequest) async -> String {
        let bridged = V2SocketRequest(bridging: request)
        let id = bridged.id
        let params = bridged.params
        do {
            switch bridged.method {
            case "android.list":
                return v2Ok(id: id, result: await androidEmulatorListPayload(params: params))
            case "android.open":
                return try await androidEmulatorOpen(id: id, params: params, request: request)
            default:
                break
            }

            let target = try await resolveAndroidEmulatorTarget(request: request)
            let coordinator = await MainActor.run { target.panel.coordinator }
            var payload: [String: Any] = [
                "surface_id": target.surfaceID.uuidString,
                "surface_ref": v2Ref(kind: .surface, uuid: target.surfaceID),
            ]

            switch bridged.method {
            case "android.context":
                payload.merge(await androidEmulatorPanePayload(coordinator)) { _, new in new }
            case "android.tap":
                // `text` taps the best-matching element; coordinates tap a point. Either way the
                // response names the element that received the tap so agents can confirm it.
                let describe = v2Bool(params, "describe") ?? true
                if let query = v2String(params, "text"), !query.isEmpty {
                    let tree = try await coordinator.uiHierarchy().hierarchy
                    let (element, matches) = try tree.match(text: query)
                    try await coordinator.tap(x: Int(element.center.x), y: Int(element.center.y))
                    payload["x"] = Int(element.center.x)
                    payload["y"] = Int(element.center.y)
                    payload["element"] = element.dictionary
                    payload["matches"] = matches
                } else {
                    let (x, y) = try androidPoint(params, "x", "y")
                    if describe, let tree = try? await coordinator.uiHierarchy(settle: false).hierarchy,
                       let element = tree.element(at: CGPoint(x: x, y: y)) {
                        payload["element"] = element.dictionary
                    }
                    try await coordinator.tap(x: x, y: y)
                    payload["x"] = x
                    payload["y"] = y
                }
            case "android.long_press":
                let (x, y) = try androidPoint(params, "x", "y")
                try await coordinator.longPress(x: x, y: y, milliseconds: try androidDuration(params, default: 800))
            case "android.swipe":
                let (x1, y1) = try androidPoint(params, "x1", "y1")
                let (x2, y2) = try androidPoint(params, "x2", "y2")
                try await coordinator.swipe(
                    from: CGPoint(x: x1, y: y1),
                    to: CGPoint(x: x2, y: y2),
                    milliseconds: try androidDuration(params, default: 300)
                )
            case "android.type":
                guard let text = params["text"] as? String, !text.isEmpty else {
                    return v2Error(id: id, code: "invalid_params", message: String(localized: "socket.android.textRequired", defaultValue: "text is required"))
                }
                try await coordinator.type(text)
            case "android.key":
                guard let name = v2String(params, "key"), let key = AndroidEmulatorKey(name: name) else {
                    let names = AndroidEmulatorKey.allCases.map { "\($0)" }.joined(separator: ", ")
                    return v2Error(id: id, code: "invalid_params", message: String(localized: "socket.android.keyInvalid", defaultValue: "key must be one of: \(names)"))
                }
                try await coordinator.press(key)
            case "android.screenshot":
                let (png, settled) = try await coordinator.screenshotPNG(settle: v2Bool(params, "settle") ?? true)
                payload["settled"] = settled
                let path = v2String(params, "path")
                    ?? FileManager.default.temporaryDirectory
                        .appending(path: "cmux-android-\(target.surfaceID.uuidString.prefix(8)).png").path
                let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
                try png.write(to: url)
                payload["path"] = url.path
                payload["bytes"] = png.count
            case "android.ui":
                let (xml, tree) = try await coordinator.uiHierarchy(settle: v2Bool(params, "settle") ?? true)
                switch v2String(params, "format") ?? "compact" {
                case "xml":
                    payload["xml"] = xml
                case "json":
                    payload["elements"] = tree.elements.filter(\.isInteresting).map(\.dictionary)
                default:
                    payload["text"] = tree.compactDescription()
                }
            case "android.foreground":
                payload["activity"] = try await coordinator.foregroundActivity() ?? NSNull()
            case "android.install":
                guard let apk = v2String(params, "apk") else {
                    return v2Error(id: id, code: "invalid_params", message: String(localized: "socket.android.apkRequired", defaultValue: "apk path is required"))
                }
                payload["output"] = try await coordinator.install(apk: URL(fileURLWithPath: (apk as NSString).expandingTildeInPath))
            case "android.stop":
                await MainActor.run { coordinator.stop() }
            default:
                return v2Error(id: id, code: "method_not_found", message: "Unknown method")
            }
            return v2Ok(id: id, result: payload)
        } catch let failure as AndroidEmulatorTargetFailure {
            switch failure {
            case .notFound:
                return v2Error(id: id, code: "not_found", message: String(localized: "socket.android.noPane", defaultValue: "No Android Emulator pane found. Open one with `cmux android open`."))
            case .notAndroid:
                return v2Error(id: id, code: "invalid_target", message: String(localized: "socket.android.notAndroid", defaultValue: "That surface is not an Android Emulator pane."))
            case let .ambiguous(count):
                return v2Error(
                    id: id,
                    code: "ambiguous_target",
                    message: String(localized: "socket.android.ambiguous", defaultValue: "More than one Android Emulator pane is open; pass --surface <ref>."),
                    data: ["count": count]
                )
            }
        } catch let error as AndroidPointError {
            return v2Error(id: id, code: "invalid_params", message: error.message)
        } catch is AndroidEmulatorDisplayOffError {
            return v2Error(id: id, code: "display_off", message: String(localized: "socket.android.displayOff", defaultValue: "The emulator display is off. Wake it with `cmux android key power` and try again."))
        } catch {
            return v2Error(id: id, code: "android_error", message: String(describing: error))
        }
    }

    private struct AndroidPointError: Error {
        let message: String
    }

    /// Device-pixel coordinates. Rejects non-finite and out-of-range values instead of
    /// trapping on the Int/Int32 conversions downstream.
    private nonisolated func androidPoint(_ params: [String: Any], _ xKey: String, _ yKey: String) throws -> (Int, Int) {
        guard let x = androidNumber(params[xKey]), let y = androidNumber(params[yKey]),
              Self.androidCoordinateRange.contains(x), Self.androidCoordinateRange.contains(y) else {
            throw AndroidPointError(message: String(localized: "socket.android.coordinatesInvalid", defaultValue: "\(xKey) and \(yKey) are required device-pixel coordinates between 0 and 100000"))
        }
        return (Int(x.rounded()), Int(y.rounded()))
    }

    private nonisolated static let androidCoordinateRange: ClosedRange<Double> = 0...100_000

    /// Optional gesture duration in milliseconds, bounded to 1 ms...60 s.
    private nonisolated func androidDuration(_ params: [String: Any], default fallback: Int) throws -> Int {
        guard params["duration_ms"] != nil, !(params["duration_ms"] is NSNull) else { return fallback }
        guard let value = androidNumber(params["duration_ms"]), (1...60_000).contains(value) else {
            throw AndroidPointError(message: String(localized: "socket.android.durationInvalid", defaultValue: "duration_ms must be between 1 and 60000"))
        }
        return Int(value.rounded())
    }

    private nonisolated func androidNumber(_ raw: Any?) -> Double? {
        let value: Double?
        if let n = raw as? NSNumber {
            // JSON booleans bridge to NSNumber; they are not coordinates or durations.
            guard CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
            value = n.doubleValue
        } else if let s = raw as? String {
            value = Double(s.trimmingCharacters(in: .whitespaces))
        } else {
            value = nil
        }
        guard let value, value.isFinite else { return nil }
        return value
    }

    // MARK: Targets

    /// Picks the pane a command targets: an explicit `surface_id`; else, inside the caller's
    /// routed workspace, its focused Android pane or its only one; else the only Android pane
    /// anywhere. Focus in *other* workspaces never decides — several candidates is ambiguous.
    private nonisolated func resolveAndroidEmulatorTarget(request: ControlRequest) async throws -> AndroidEmulatorTarget {
        let result: Result<AndroidEmulatorTarget, AndroidEmulatorTargetFailure> = try await v2MainAsync {
            let params = V2SocketRequest(bridging: request).params
            if let selector = params["surface_id"], !(selector is NSNull) {
                // An explicit selector must resolve; never fall back to another pane.
                guard let surfaceID = self.v2UUID(params, "surface_id") else { return .failure(.notFound) }
                guard let workspace = self.androidWorkspace(containing: surfaceID) else { return .failure(.notFound) }
                guard let panel = workspace.panels[surfaceID] as? AndroidEmulatorPanel else { return .failure(.notAndroid) }
                return .success(AndroidEmulatorTarget(panel: panel, surfaceID: surfaceID))
            }
            if let tabManager = self.v2ResolveTabManager(params: params),
               let workspace = self.v2ResolveWorkspace(params: params, tabManager: tabManager) {
                let local = Self.androidPanels(in: workspace)
                if let focused = local.first(where: { workspace.focusedPanelId == $0.id }) {
                    return .success(AndroidEmulatorTarget(panel: focused, surfaceID: focused.id))
                }
                if local.count == 1 {
                    return .success(AndroidEmulatorTarget(panel: local[0], surfaceID: local[0].id))
                }
                if local.count > 1 { return .failure(.ambiguous(local.count)) }
            }
            let all = self.allAndroidWorkspaces().flatMap(Self.androidPanels(in:))
            switch all.count {
            case 0: return .failure(.notFound)
            case 1: return .success(AndroidEmulatorTarget(panel: all[0], surfaceID: all[0].id))
            default: return .failure(.ambiguous(all.count))
            }
        }
        return try result.get()
    }

    @MainActor
    private static func androidPanels(in workspace: Workspace) -> [AndroidEmulatorPanel] {
        workspace.panels.values
            .compactMap { $0 as? AndroidEmulatorPanel }
            .sorted { $0.id.uuidString < $1.id.uuidString }
    }

    @MainActor
    private func allAndroidWorkspaces() -> [Workspace] {
        guard let appDelegate = AppDelegate.shared else { return [] }
        var seen = Set<ObjectIdentifier>()
        return appDelegate.mainWindowContexts.values
            .map(\.tabManager)
            .filter { seen.insert(ObjectIdentifier($0)).inserted }
            .flatMap(\.tabs)
    }

    @MainActor
    private func androidWorkspace(containing surfaceID: UUID) -> Workspace? {
        allAndroidWorkspaces().first { $0.panels[surfaceID] != nil }
    }

    // MARK: Payloads

    private nonisolated func androidEmulatorPanePayload(_ coordinator: AndroidEmulatorPaneCoordinator) async -> [String: Any] {
        await MainActor.run {
            var payload: [String: Any] = [
                "status": Self.androidStatusName(coordinator.status),
                "avd": coordinator.preferredAVDID ?? NSNull(),
                "device_name": coordinator.displayName,
                "owns_emulator": coordinator.ownsEmulator,
            ]
            if case let .failed(message) = coordinator.status { payload["error"] = message }
            if let emulator = coordinator.emulator {
                payload["serial"] = emulator.adbSerial
                payload["grpc_port"] = emulator.grpcPort
            }
            if coordinator.deviceSize != .zero {
                payload["width"] = Int(coordinator.deviceSize.width)
                payload["height"] = Int(coordinator.deviceSize.height)
            }
            return payload
        }
    }

    private nonisolated static func androidStatusName(_ status: AndroidEmulatorPaneCoordinator.Status) -> String {
        switch status {
        case .choosingDevice: return "choosing_device"
        case .launching: return "launching"
        case .booting: return "booting"
        case .streaming: return "streaming"
        case .failed: return "failed"
        }
    }

    private nonisolated func androidEmulatorListPayload(params: [String: Any]) async -> [String: Any] {
        let avds = AndroidVirtualDevice.list().map { device -> [String: Any] in
            ["id": device.id, "name": device.displayName, "api_level": device.apiLevel ?? NSNull()]
        }
        let running = RunningEmulator.discover().map { emulator -> [String: Any] in
            ["avd": emulator.avdID, "name": emulator.avdName, "serial": emulator.adbSerial, "grpc_port": emulator.grpcPort, "pid": Int(emulator.pid)]
        }
        let coordinators: [(UUID, AndroidEmulatorPaneCoordinator)] = await MainActor.run {
            self.allAndroidWorkspaces()
                .flatMap { $0.panels.values.compactMap { $0 as? AndroidEmulatorPanel } }
                .map { ($0.id, $0.coordinator) }
        }
        var panes: [[String: Any]] = []
        for (surfaceID, coordinator) in coordinators {
            var pane = await androidEmulatorPanePayload(coordinator)
            pane["surface_id"] = surfaceID.uuidString
            pane["surface_ref"] = v2Ref(kind: .surface, uuid: surfaceID)
            panes.append(pane)
        }
        return [
            "sdk": AndroidSDK.locate()?.root.path ?? NSNull(),
            "avds": avds,
            "running": running,
            "panes": panes,
        ]
    }

    private nonisolated func androidEmulatorOpen(id: Any?, params: [String: Any], request: ControlRequest) async throws -> String {
        let avd = v2String(params, "avd")
        if let avd, !AndroidVirtualDevice.list().contains(where: { $0.id == avd }),
           !RunningEmulator.discover().contains(where: { $0.avdID == avd }) {
            return v2Error(id: id, code: "not_found", message: String(localized: "socket.android.unknownAVD", defaultValue: "No Android Virtual Device named \(avd). Run `cmux android list`."))
        }
        // v2MainAsync carries the socket focus policy onto main, so a pane opened by an agent
        // does not take focus unless the caller passed --focus.
        let opened: UUID? = try await v2MainAsync {
            let params = V2SocketRequest(bridging: request).params
            guard let tabManager = self.v2ResolveTabManager(params: params),
                  let workspace = self.v2ResolveWorkspace(params: params, tabManager: tabManager) else { return nil }
            let focus = self.v2Bool(params, "focus") ?? false
            let panel: AndroidEmulatorPanel?
            if self.v2Bool(params, "tab") ?? false, let paneId = workspace.bonsplitController.focusedPaneId {
                panel = workspace.newAndroidEmulatorSurface(inPane: paneId, avdID: avd, focus: focus)
            } else {
                panel = workspace.openAndroidEmulatorBesideFocusedSurface(
                    avdID: avd,
                    besidePanelId: self.v2UUID(params, "surface_id"),
                    focus: focus
                )
            }
            return panel?.id
        }
        guard let opened else {
            return v2Error(id: id, code: "unavailable", message: String(localized: "socket.android.openFailed", defaultValue: "Could not open an Android Emulator pane here."))
        }
        return v2Ok(id: id, result: [
            "surface_id": opened.uuidString,
            "surface_ref": v2Ref(kind: .surface, uuid: opened),
            "avd": avd ?? NSNull(),
        ])
    }
}
