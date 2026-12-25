import Foundation
import Testing
@testable import CmuxNextAgentPane

struct AcpmuxPersonLineDecodeTests {
    @Test func decodePreservesMethodNotFoundCode() throws {
        let data = Data(#"{"jsonrpc":"2.0","id":7,"error":{"code":-32601,"message":"Method not found"}}"#.utf8)
        let reply = try #require(AcpmuxPersonLine.decode(data))
        #expect(reply.id == 7)
        #expect(reply.result == nil)
        #expect(reply.code == -32601)
        #expect(reply.error == "Method not found")
        #expect(reply.reason == nil)
    }

    @Test func decodeReadsReasonAndFallsBackToDataCode() throws {
        let withReason = Data(#"{"jsonrpc":"2.0","id":8,"error":{"code":-32001,"message":"refused","data":{"reason":"permission.person_required","code":"ignored"}}}"#.utf8)
        let r1 = try #require(AcpmuxPersonLine.decode(withReason))
        #expect(r1.code == -32001)
        #expect(r1.reason == "permission.person_required")

        let withCodeOnly = Data(#"{"jsonrpc":"2.0","id":9,"error":{"code":-32602,"message":"bad","data":{"code":"claude_token.bad_code"}}}"#.utf8)
        let r2 = try #require(AcpmuxPersonLine.decode(withCodeOnly))
        #expect(r2.code == -32602)
        #expect(r2.reason == "claude_token.bad_code")
    }
}
