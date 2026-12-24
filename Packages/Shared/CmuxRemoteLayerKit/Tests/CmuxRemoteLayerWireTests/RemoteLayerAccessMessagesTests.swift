import Foundation
import Testing
@testable import CmuxRemoteLayerWire

/// A helper's access to cmux on the wire (PROTOCOL.md, "Using cmux from a helper"): `hello.cmux` and `access`. Both are
/// additions an older peer skips, and cmux alone states a level.
@Suite("Access messages")
struct RemoteLayerAccessMessagesTests {
    static let geometry = M.Geometry(width: 1, height: 2, screenX: 3, screenY: 4, scale: 2)
    static let appearance = M.Appearance(dark: true, background: "#000000", foreground: "#ffffff", accent: "#0000ff")

    static func feed(_ line: String) throws -> [RemoteLayerMessage] {
        var framing = RemoteLayerFraming()
        return try framing.feed(Data(line.utf8 + [0x0A]))
    }

    @Test("hello round-trips with and without cmux, and writes no cmux key without it")
    func helloRoundTrips() throws {
        let facts = M.CmuxAccess(access: .see, socket: "/tmp/cmux.sock", cli: "/Applications/cmux.app/Contents/Resources/bin/cmux",
                                 env: ["CMUX_SOCKET_PATH": "/tmp/cmux.sock", "CMUX_TAG": "dev"])
        let with = M.Hello(geometry: Self.geometry, appearance: Self.appearance, focused: true, active: true, cmux: facts)
        #expect(try roundTrip(.hello(with)) == [.hello(with)])
        let object = try jsonObject(.hello(with))
        let cmux = try #require(object["cmux"] as? [String: Any])
        #expect(cmux["api"] as? Int == 1)
        #expect(cmux["access"] as? String == "see")
        #expect(cmux["socket"] as? String == "/tmp/cmux.sock")
        #expect((cmux["env"] as? [String: String])?["CMUX_TAG"] == "dev")
        #expect(cmux["blocked"] == nil)
        let without = M.Hello(geometry: Self.geometry, appearance: Self.appearance, focused: true, active: true)
        #expect(try roundTrip(.hello(without)) == [.hello(without)])
        #expect(try jsonObject(.hello(without))["cmux"] == nil)
    }

    @Test("an older cmux's hello, without cmux, still decodes")
    func oldHelloDecodes() throws {
        let line = ##"{"t":"hello","version":1,"geometry":{"width":1,"height":2,"screenX":3,"screenY":4,"scale":2},"##
            + ##""appearance":{"dark":true,"background":"#000000","foreground":"#ffffff","accent":"#0000ff"},"focused":false,"active":true}"##
        let expected = M.Hello(version: 1, geometry: Self.geometry, appearance: Self.appearance, focused: false, active: true)
        #expect(try Self.feed(line) == [.hello(expected)])
        guard case .hello(let hello)? = try Self.feed(line).first else {
            Issue.record("not a hello")
            return
        }
        #expect(hello.cmux == nil)
    }

    @Test("a level with no access carries only api and access")
    func noAccessIsSmall() throws {
        let hello = M.Hello(geometry: Self.geometry, appearance: Self.appearance, focused: true, active: true,
                            cmux: M.CmuxAccess(access: .none))
        let cmux = try #require(try jsonObject(.hello(hello))["cmux"] as? [String: Any])
        #expect(Set(cmux.keys) == ["api", "access"])
        #expect(cmux["access"] as? String == "none")
    }

    @Test("access round-trips, its optional keys absent when nil")
    func accessRoundTrips() throws {
        let granted = M.Access(access: .control, socket: "/tmp/cmux.sock", cli: "/bin/cmux", env: ["CMUX_HELPER_ID": "h1"])
        #expect(try roundTrip(.access(granted)) == [.access(granted)])
        #expect(RemoteLayerMessage.access(granted).type == "access")
        #expect(RemoteLayerMessage.access(granted).inputSequence == nil)
        let removed = M.Access(access: .none)
        #expect(try roundTrip(.access(removed)) == [.access(removed)])
        #expect(try Set(jsonObject(.access(removed)).keys) == ["t", "access"])
        let blocked = M.Access(access: .none, blocked: "preview", request: 4, answer: "declined")
        #expect(try roundTrip(.access(blocked)) == [.access(blocked)])
        #expect(try Set(jsonObject(.access(blocked)).keys) == ["t", "access", "blocked", "request", "answer"])
    }

    @Test("keys a reader does not know are ignored, and so is a missing api")
    func extraKeysAreIgnored() throws {
        let access = try Self.feed(#"{"t":"access","access":"see","socket":"/s","later":{"a":[1,2]},"expires":12}"#)
        #expect(access == [.access(M.Access(access: .see, socket: "/s"))])
        let line = ##"{"t":"hello","version":1,"geometry":{"width":1,"height":2,"screenX":3,"screenY":4,"scale":2},"##
            + ##""appearance":{"dark":true,"background":"#000000","foreground":"#ffffff","accent":"#0000ff"},"focused":false,"active":true,"##
            + ##""cmux":{"access":"control","cli":"/c","quota":9}}"##
        let expected = M.Hello(version: 1, geometry: Self.geometry, appearance: Self.appearance, focused: false, active: true,
                               cmux: M.CmuxAccess(api: 1, access: .control, cli: "/c"))
        #expect(try Self.feed(line) == [.hello(expected)])
    }

    @Test("a level this build does not know reads as none, never as more")
    func unknownLevelIsNone() throws {
        #expect(try Self.feed(#"{"t":"access","access":"everything"}"#) == [.access(M.Access(access: .none))])
    }

    @Test("levels are ordered none, see, control")
    func levelsAreOrdered() {
        #expect(M.AccessLevel.none < M.AccessLevel.see)
        #expect(M.AccessLevel.see < M.AccessLevel.control)
        #expect(M.AccessLevel.control >= M.AccessLevel.see)
        #expect(M.AccessLevel.allCases.sorted() == [M.AccessLevel.none, .see, .control])
        #expect(M.AccessLevel.allCases.map(\.rawValue) == ["none", "see", "control"])
    }
}
