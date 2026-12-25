import AppKit
@testable import CmuxRemoteLayerKit
import CmuxRemoteLayerWire
import Darwin
import Testing

@MainActor @Suite(.serialized)
struct RemoteLayerSurfaceTests {
    typealias Message = RemoteLayerMessage

    /// Needs a display: reports skipped, not passed, on a headless runner.
    @Test(.enabled("needs a display") { await MainActor.run { !NSScreen.screens.isEmpty } })
    func oneConnectionHasSeparateWindowsAndKeepsAccessAfterClosing() async throws {
        RemoteLayerApplication.adopt(.shared)
        var pair: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        let control = try FakeControlSocket { line in
            if line.contains("events.stream") {
                return [#"{"type":"ack","subscription_id":"s1","replay_count":0}"#,
                        #"{"type":"event","seq":1,"name":"workspace.created","category":"workspace","payload":{"id":"w1"}}"#]
            }
            return [#"{"id":1,"ok":true,"result":{"enabled":true}}"#]
        }
        defer { control.close() }
        var opened: [[String]] = []
        var idle: [Bool] = []
        var states: [Message.SurfaceStateValue] = []
        var quits = 0
        var lifecycle: [(Message.LifecycleEvent, Bool, Bool, Int)] = []
        var messages: [Message] = []
        let helper = RemoteLayerHelper(name: "test") { open, cmux in
            opened.append(open.args)
            #expect(cmux.access == .see)
            return RemoteLayerSurface(view: NSView())
        }
        var connections: [Bool] = []
        helper.onConnection = { [weak helper] connected in
            connections.append(connected)
            if connected { #expect(helper?.cmux.access == .see) }
        }
        helper.onIdle = { idle.append($0) }
        helper.onWillQuit = { quits += 1 }
        // Every lifecycle event, with the state it left behind; willQuit before the helper's flush.
        helper.onLifecycle = { [weak helper] in lifecycle.append(($0.event, helper?.isActive ?? false, helper?.isIdle ?? false, quits)) }
        helper.onSurfaceState = { states.append($0.state) }
        let host = RemoteLayerMainChannel(fd: pair[1], label: "helper-test", onMessage: { messages.append($0) }, onClose: { _ in })
        defer { host.close() }
        helper.connect(fd: pair[0], exitWhenClosed: false)
        let rect = Message.Geometry(width: 180, height: 95, screenX: 0, screenY: 0, scale: 2)
        let look = Message.Appearance(dark: true, background: "#111111", foreground: "#eeeeee", accent: "#aa1177")
        host.send(.hello(.init(version: 1, geometry: rect, appearance: look, focused: false, active: false, cmux: .init(access: .see, socket: control.path))))
        host.send(.lifecycle(.init(event: .idle)))
        host.send(.lifecycle(.init(event: .cmuxActive)))
        try await until { idle == [true] && helper.isActive }
        // App-level state reads the same with no surface open.
        #expect(helper.surfaces.isEmpty)
        #expect(helper.isIdle)
        #expect(connections == [true])
        let (events, _) = await RemoteLayerCmuxRequestTests.drain(helper.cmux.events(["workspace"]))
        #expect(events.first?["name"].stringValue == "workspace.created")
        helper.requestSurface(args: ["first"])
        try await until { messages.contains(.surfaceRequest(.init(args: ["first"]))) }
        for id in ["a", "b"] {
            host.send(.surfaceOpen(.init(id: id, geometry: rect, appearance: look, focus: .init(focused: false), args: [id])))
        }
        host.send(.surface(id: "a", message: .ping(.init(seq: 10))))
        host.send(.surface(id: "b", message: .ping(.init(seq: 11))))
        try await until { messages.contains(.surface(id: "b", message: .ack(.init(seq: 11)))) }
        #expect(messages.contains(.surface(id: "a", message: .ack(.init(seq: 10)))))
        #expect(opened == [["a"], ["b"]])
        let first = try #require(helper.surfaces["a"])
        let second = try #require(helper.surfaces["b"])
        #expect(first.window !== second.window)
        let contexts = messages.compactMap { message -> UInt32? in
            if case .surface(_, .context(let context)) = message { return context.id }
            return nil
        }
        #expect(Set(contexts).count == 2)
        host.send(.surfaceState(.init(id: "a", state: .hidden, reason: .occluded)))
        host.send(.surface(id: "a", message: .geometry(.init(width: 333, height: 444, screenX: 0, screenY: 0, scale: 2))))
        host.send(.lifecycle(.init(event: .resumed)))
        try await until { idle == [true, false] }
        #expect(!helper.isIdle)
        #expect(first.drawingPaused && first.frameSignal == nil)
        #expect(!second.drawingPaused)
        #expect(first.stage.frame.width == 180)
        host.send(.surfaceState(.init(id: "a", state: .visible)))
        host.send(.surfaceState(.init(id: "a", state: .closed)))
        host.send(.surfaceClose(.init(id: "b")))
        host.send(.lifecycle(.init(event: .accessChanged, access: .init(access: .control, socket: control.path))))
        try await until { helper.cmux.access == .control }
        #expect(helper.surfaces.isEmpty)
        #expect(states == [.hidden, .visible, .closed])
        #expect(connections == [true])
        let permission = try await helper.cmux.call("notifications.status")
        #expect(permission["enabled"].boolValue == true)
        #expect(control.requests.last?.contains("notifications.status") == true)
        host.send(.lifecycle(.init(event: .willQuit)))
        host.send(.quit)
        try await until { host.isClosed }
        #expect(quits == 1)
        #expect(lifecycle.map(\.0) == [.idle, .cmuxActive, .resumed, .accessChanged, .willQuit])
        #expect(lifecycle.map(\.1) == [false, true, true, true, true])
        #expect(lifecycle.map(\.2) == [true, true, false, false, false])
        #expect(lifecycle.last?.3 == 0)
        try await until { !helper.isActive }
    }

    private func until(_ condition: () -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(10)) // test: bounded wait for the socket's main-queue delivery
        }
        try #require(condition())
    }
}

extension RemoteLayerSurfaceTests {
    /// Hiding a pane mid tracking loop (a menu open) ends tracking: the loop's end callback cannot reach a dropped
    /// observer, so a pane shown again would keep hover frozen and keys raw (PR #86827 review).
    /// Headless: an off-screen window and the input state only, no display or real tracking loop.
    @Test func hidingDuringTrackingLoopResetsTracking() {
        RemoteLayerApplication.adopt(.shared)
        let surface = RemoteLayerSurface(view: NSView())
        surface.pause(false)
        surface.input.tracking = true
        #expect(surface.input.hover.frozen)
        surface.pause(true)
        #expect(!surface.input.tracking)
        #expect(!surface.input.hover.frozen)
        surface.pause(false)
        #expect(!surface.input.tracking)
        surface.close()
    }
}
