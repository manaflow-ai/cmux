import Foundation
import Testing
import CmuxNextDaemonWire

struct DaemonWireTests {
    @Test(arguments: [UInt64(0), 1, UInt64.max])
    func numericHandlesRoundTrip(value: UInt64) throws {
        let handle = SurfaceID(rawValue: value)
        let bytes = try JSONEncoder().encode(handle)
        #expect(String(decoding: bytes, as: UTF8.self) == String(value))
        #expect(try JSONDecoder().decode(SurfaceID.self, from: bytes) == handle)
    }

    @Test func durableIDsAcceptLegacyNumbersAndEncodeStrings() throws {
        let decoder = JSONDecoder()
        let legacy = try decoder.decode(WorkspaceKey.self, from: Data("123".utf8))
        #expect(legacy.rawValue == "123")
        #expect(try decoder.decode(WorkspaceKey.self, from: Data("\"123\"".utf8)) == legacy)
        #expect(String(decoding: try JSONEncoder().encode(legacy), as: UTF8.self) == "\"123\"")
        #expect(throws: DecodingError.self) {
            try decoder.decode(WorkspaceKey.self, from: Data("null".utf8))
        }
    }

    @Test func opaqueJSONPreservesNestedValues() throws {
        let value: JSONValue = .object(["payload": .array([.null, .bool(true), .number(1.5), .string("x")])])
        let bytes = try JSONEncoder().encode(value)
        #expect(try JSONDecoder().decode(JSONValue.self, from: bytes) == value)
        #expect(value["payload"]?.arrayValue?.count == 4)
        #expect(value["missing"] == nil)
    }

    @Test func capabilityDefaultsAndEmptyResponseArePortable() throws {
        struct Probe: DaemonRequest {
            typealias Response = EmptyResponse
            static let command = "probe"
        }
        #expect(Probe.requiredCapability == nil)
        #expect(try JSONDecoder().decode(EmptyResponse.self, from: Data("{}".utf8)) == EmptyResponse())
    }

    @Test func errorPredicatesKeepTheirSpecificity() {
        let missing = DaemonError.command(cmd: "probe", message: "missing", code: "surface.not_found")
        #expect(missing.isSurfaceNotFound)
        #expect(DaemonError.surfaceNotFound(missing))
        #expect(!missing.isWorkspaceNotFound)
        #expect(!missing.isLostConnection)
        let workspace = DaemonError.command(cmd: "probe", message: "missing", code: "selector.not_found",
                                            details: .object(["scope": .string("workspace")]))
        #expect(workspace.isWorkspaceNotFound)
        let other = DaemonError.command(cmd: "probe", message: "invalid", code: "validation.invalid",
                                        details: .object(["error": .string("other error")]))
        #expect(!other.isUnknownOperation)
        let unknown = DaemonError.command(cmd: "probe", message: "invalid", code: "validation.invalid",
                                          details: .object(["error": .string("unknown variant")]))
        #expect(unknown.isUnknownOperation)
        #expect(DaemonError.timedOut("probe").isMissedDeadline)
        #expect(DaemonError.connectionClosed(reason: "probe").isLostConnection)
    }
}
