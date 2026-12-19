import Foundation
import Testing
@testable import CmuxRemoteLayerWire

@Suite("remote layer surfaces")
struct RemoteLayerSurfaceMessageTests {
    private let geometry = RemoteLayerMessage.Geometry(width: 320, height: 200, screenX: 10, screenY: 20, scale: 2)
    private let appearance = RemoteLayerMessage.Appearance(dark: true, background: "#111111", foreground: "#ffffff", accent: "#0a84ff")

    @Test func surfaceOpenRoundTripsWithArguments() throws {
        let message = RemoteLayerMessage.surfaceOpen(.init(id: "surface-a", geometry: geometry, appearance: appearance,
                                                           focus: .init(focused: true), args: ["preview", "42"]))
        let line = RemoteLayerFraming.encode(message)
        var framing = RemoteLayerFraming()
        let decoded = try framing.feed(line).first
        #expect(decoded == message)
        #expect(String(decoding: line, as: UTF8.self).contains("surface.open"))
    }

    @Test func addressedMessagesKeepTheSurfaceId() throws {
        let input = RemoteLayerMessage.mouse(.init(seq: 7, kind: .down, x: 4, y: 5))
        let message = RemoteLayerMessage.surface(id: "surface-b", message: input)
        let line = RemoteLayerFraming.encode(message)
        #expect(String(decoding: line, as: UTF8.self).contains("surface-b"))
        var framing = RemoteLayerFraming()
        #expect(try framing.feed(line).first == message)
    }

    @Test func unknownSurfaceStateIsForwardCompatible() throws {
        let data = Data(#"{"t":"surface","id":"surface-c","state":"future_state"}"#.utf8)
        let decoded = try JSONDecoder().decode(RemoteLayerMessage.self, from: data)
        guard case .surfaceState(let state) = decoded else {
            Issue.record("expected a surface state")
            return
        }
        #expect(state.state == .unknown)
    }

    @Test func lifecycleCarriesAppearanceAndAccess() throws {
        let message = RemoteLayerMessage.lifecycle(.init(event: .appearance, appearance: appearance, access: .init(access: .see)))
        let line = RemoteLayerFraming.encode(message)
        var framing = RemoteLayerFraming()
        #expect(try framing.feed(line).first == message)
    }

    @Test func unknownLifecycleEventIsForwardCompatible() throws {
        let data = Data(#"{"t":"lifecycle","event":"future_event"}"#.utf8)
        let decoded = try JSONDecoder().decode(RemoteLayerMessage.self, from: data)
        guard case .lifecycle(let lifecycle) = decoded else {
            Issue.record("expected a lifecycle message")
            return
        }
        #expect(lifecycle.event == .unknown)
    }

    @Test func unknownSurfaceReasonIsForwardCompatible() throws {
        let data = Data(#"{"t":"surface","id":"surface-c","state":"visible","reason":"future_reason"}"#.utf8)
        let decoded = try JSONDecoder().decode(RemoteLayerMessage.self, from: data)
        guard case .surfaceState(let state) = decoded else {
            Issue.record("expected a surface state")
            return
        }
        #expect(state.reason == .unknown)
    }
}

extension RemoteLayerSurfaceMessageTests {
    @Test func rejectRecursiveSurfaceEnvelopes() {
        let nested = RemoteLayerMessage.surface(id: "outer", message: .surface(id: "inner", message: .frame))
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(RemoteLayerMessage.self, from: RemoteLayerFraming.encode(nested))
        }
    }
}
