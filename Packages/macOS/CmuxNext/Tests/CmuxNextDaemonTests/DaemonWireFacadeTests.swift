import Foundation
import Testing
import CmuxNextDaemon

struct DaemonWireFacadeTests {
    @Test func numericAndDurableIDsKeepTheirWireEncoding() throws {
        let surface: CmuxNextDaemon.SurfaceID = 42
        let encoded = try JSONEncoder().encode(surface)
        #expect(String(decoding: encoded, as: UTF8.self) == "42")
        let decoded = try JSONDecoder().decode(SurfaceID.self, from: encoded)
        #expect(decoded == surface)
        let key = try JSONDecoder().decode(WorkspaceKey.self, from: Data("123".utf8))
        #expect(key.rawValue == "123")
    }

    @Test func publicRequestAndErrorValuesRemainAvailableThroughDaemon() throws {
        let response = try JSONDecoder().decode(EmptyResponse.self, from: Data("{}".utf8))
        #expect(response == EmptyResponse())
        let refusal = DaemonError.command(cmd: "probe", message: "missing", code: "surface.not_found")
        #expect(refusal.isSurfaceNotFound)
        let unknown = DaemonError.command(cmd: "probe", message: "invalid", code: "validation.invalid",
                                          details: .object(["error": .string("unknown variant")]))
        #expect(unknown.isUnknownOperation)
    }
}
