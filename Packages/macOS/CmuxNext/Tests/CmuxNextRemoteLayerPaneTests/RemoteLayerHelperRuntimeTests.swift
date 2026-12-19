import AppKit
@testable import CmuxNextRemoteLayerPane
import CmuxRemoteLayerWire
import Testing

@MainActor @Suite(.serialized)
struct RemoteLayerHelperRuntimeTests {
    @Test func twoSurfacesShareOneHelperProcess() async throws {
        let launcher = RemoteLayerPaneSessionTests.StandInLauncher()
        let source = RemoteLayerPaneSessionTests.source
        let runtime = RemoteLayerHelperRuntime(source: source, launcher: launcher)
        let geometry = RemoteLayerMessage.Geometry(width: 320, height: 200, screenX: 0, screenY: 0, scale: 2)
        let appearance = RemoteLayerMessage.Appearance(dark: false, background: "#ffffff", foreground: "#000000", accent: "#0a84ff")
        let first = try await runtime.registerSurface(id: "one", onMessage: { _ in }, onClose: { _ in })
        let second = try await runtime.registerSurface(id: "two", onMessage: { _ in }, onClose: { _ in })
        _ = first.channel.send(.hello(.init(geometry: geometry, appearance: appearance, focused: true, active: true)))
        _ = second.channel.send(.hello(.init(geometry: geometry, appearance: appearance, focused: false, active: true)))
        try await RemoteLayerPaneSessionTests.until { launcher.helpers.count == 1 }
        let helper = try #require(launcher.helpers.first)
        try await RemoteLayerPaneSessionTests.until { helper.messages.contains { $0.type == "hello" } }
        helper.send(.ready(.init(version: remoteLayerProtocolVersion, pid: 0, name: "stand-in")))
        try await RemoteLayerPaneSessionTests.until {
            helper.messages.filter { $0.type == "surface.open" }.count == 2
        }
        #expect(helper.messages.filter { $0.type == "hello" }.count == 1)
    }

    @Test func backgroundStartsBeforeItsFirstSurface() async throws {
        let launcher = RemoteLayerPaneSessionTests.StandInLauncher()
        let runtime = RemoteLayerHelperRuntime(source: RemoteLayerPaneSessionTests.source, launcher: launcher)
        try await runtime.startInBackground()
        try await RemoteLayerPaneSessionTests.until { launcher.helpers.count == 1 }
        let helper = try #require(launcher.helpers.first)
        try await RemoteLayerPaneSessionTests.until { helper.messages.contains { $0.type == "hello" } }
        #expect(helper.messages.filter { $0.type == "hello" }.count == 1)
        runtime.stop()
    }
}
