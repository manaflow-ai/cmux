import AppKit
@testable import CmuxNextRemoteLayerPane
import CmuxNextDesign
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

extension RemoteLayerHelperRuntimeTests {
    typealias Stand = RemoteLayerPaneSessionTests
    typealias Message = RemoteLayerMessage

    private var greeting: Message {
        .hello(.init(geometry: .init(width: 640, height: 360, screenX: 0, screenY: 0, scale: 2),
                     appearance: .init(dark: true, background: "#222222", foreground: "#eeeeee", accent: "#ff0088"),
                     focused: false, active: true))
    }

    /// A shared or background runtime starts its helper under the same Helpers: Allowed Sources rule as a pane.
    @Test func runtimeLauncherFollowsTheAllowedSourcesPolicy() async throws {
        let panes = RemoteLayerPanes(sourcePolicy: .init(.developerID))
        let runtime = await panes.runtime(for: RemoteLayerPaneSessionTests.source)
        let launcher = try #require(runtime.launcher as? RemoteLayerHelperLauncher)
        #expect(launcher.sourcePolicy.current() == .developerID)
    }

    @Test func negotiateOnePaneWithLegacyWireAndRejectUnsupportedVersions() async throws {
        for version in [1, 99] {
            let launcher = Stand.StandInLauncher()
            let runtime = RemoteLayerHelperRuntime(source: Stand.source, launcher: launcher)
            var received: [Message] = []
            let pane = try await runtime.registerSurface(id: "a", onMessage: { received.append($0) }, onClose: { _ in })
            pane.channel.send(greeting)
            pane.channel.send(.ping(.init(seq: 12)))
            let helper = try #require(launcher.helpers.first)
            try await Stand.until { !helper.messages.isEmpty }
            guard case .hello(let hello)? = helper.messages.first else { Issue.record("expected hello"); return }
            #expect(hello.version == 1 && hello.versions == [1, 2])
            helper.send(.ready(.init(version: version, pid: 0, name: "Old")))
            if version == 1 {
                helper.send(.context(.init(id: 42)))
                try await Stand.until { received.contains(.context(.init(id: 42))) && helper.messages.count >= 2 }
                #expect(helper.messages.last == .ping(.init(seq: 12)))
                #expect(!helper.messages.contains { $0.type.hasPrefix("surface") })
                pane.channel.close()
            } else {
                try await Stand.until { !runtime.isRunning }
                #expect(!runtime.supervising)
            }
        }
    }

    @Test func routedContextsSurviveSiblingCloseAndIgnoreStaleReplies() async throws {
        let launcher = Stand.StandInLauncher()
        let runtime = RemoteLayerHelperRuntime(source: Stand.source, launcher: launcher)
        try await runtime.startInBackground()
        defer { runtime.stop() }
        let helper = try #require(launcher.helpers.first)
        var requests: [[String]] = []
        var access: [Int] = []
        runtime.onSurfaceRequest = { requests.append($0.args) }
        runtime.onAccessRequest = { access.append($0.id) }
        helper.send(.ready(.init(pid: 0, name: "Watch")))
        helper.send(.accessRequest(.init(id: 3, access: .see)))
        helper.send(.surfaceRequest(.init(args: ["file"])))
        try await Stand.until { requests == [["file"]] && access == [3] }
        var left: [Message] = []
        var right: [Message] = []
        let a = try await runtime.registerSurface(id: "left", args: ["file"], onMessage: { left.append($0) }, onClose: { _ in })
        let b = try await runtime.registerSurface(id: "right", onMessage: { right.append($0) }, onClose: { _ in })
        a.channel.send(greeting)
        b.channel.send(greeting)
        helper.send(.surface(id: "left", message: .context(.init(id: 21))))
        helper.send(.surface(id: "right", message: .context(.init(id: 34))))
        try await Stand.until { right.count == 1 }
        #expect(left == [.context(.init(id: 21))])
        #expect(right == [.context(.init(id: 34))])
        a.channel.close()
        helper.send(.surface(id: "left", message: .context(.init(id: 55))))
        helper.send(.context(.init(id: 88)))
        helper.send(.surface(id: "right", message: .title(.init(text: "ok"))))
        try await Stand.until { right.count >= 2 }
        #expect(left.count == 1 && right.count == 2)
        b.channel.close()
        try await Stand.until { helper.messages.contains(.surfaceState(.init(id: "right", state: .closed))) }
        #expect(runtime.isRunning && runtime.surfaces.isEmpty)
        #expect(helper.messages.contains { if case .surfaceOpen(let value) = $0 { value.args == ["file"] } else { false } })
    }

    @Test func hiddenSurfaceSkipsResizeAndReportsLatestGeometryOnReveal() async throws {
        let launcher = Stand.StandInLauncher()
        let runtime = RemoteLayerHelperRuntime(source: Stand.source, launcher: launcher)
        let session = RemoteLayerPaneSession(source: Stand.source, launcher: launcher, runtime: runtime)
        let window = Stand.host(session)
        defer { session.close(); window.close() }
        try await Stand.until { session.helloSent }
        let helper = try #require(launcher.helpers.first)
        helper.send(.ready(.init(pid: 0, name: "Watch")))
        try await Stand.until { session.readySeen }
        let id = try #require(session.surfaceID)
        // A parked workspace above the pane (WorkspaceContentView in the app) reads as a workspace switch.
        let parking = ParkedWorkspace(frame: session.view.frame)
        session.view.superview?.addSubview(parking)
        parking.addSubview(session.view)
        session.setSurfaceState(.visible)
        session.view.isHidden = true
        session.reportVisibility()
        #expect(session.visibility?.reason == .tabSwitched)
        parking.isParkedOffScreen = true
        session.sendState(.focus(.init(focused: false)))
        #expect(session.visibility?.reason == .workspaceSwitched && session.surfaceHidden)
        session.view.setFrameSize(NSSize(width: 520, height: 300))
        session.sendGeometry(.init(width: 520, height: 300, screenX: 0, screenY: 0, scale: 1), sizeChanged: true, fenceSource: nil)
        session.view.setFrameSize(NSSize(width: 600, height: 320))
        parking.isParkedOffScreen = false
        session.view.isHidden = false
        session.setSurfaceState(.focused)
        func widths() -> [Double] {
            helper.messages.compactMap {
                if case .surface(let key, .geometry(let size)) = $0, key == id { return size.width }
                return nil
            }
        }
        try await Stand.until { widths().last == 600 }
        #expect(!widths().contains(520))
        #expect(helper.messages.contains(.surfaceState(.init(id: id, state: .focused))))
    }
}

extension RemoteLayerHelperRuntimeTests {
    /// A version 1 helper's refusal of a second pane reads as copy, not a Swift case name (PR #86827 review).
    @Test func legacyOneSurfaceRefusalReadsAsCopy() {
        let reason = RemoteLayerPaneSession.endReason(RemoteLayerHelperRuntime.Failure.legacyHelperSupportsOneSurface)
        #expect(reason == RemoteLayerStrings.legacyOneSurface)
        #expect(!reason.contains("legacyHelperSupportsOneSurface"))
    }
}

/// A workspace that parks without hiding (``ParkingContainer``).
final class ParkedWorkspace: NSView, ParkingContainer {
    var isParkedOffScreen = false
}
