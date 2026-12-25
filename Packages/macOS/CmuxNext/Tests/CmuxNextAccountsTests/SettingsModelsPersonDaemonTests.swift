@testable import CmuxNextAccounts
import CmuxNextPages
import Testing

struct SettingsModelsPersonDaemonTests {
    @Test func rpcFailureMapsMethodNotFoundToUnsupported() {
        let error = SettingsModelsPersonDaemon.rpcFailure(code: -32601, reason: nil, message: "Method not found")
        #expect(error.code == "cmux.models.unsupported")
        #expect(error.message == "Method not found")
    }

    @Test func rpcFailurePrefersDaemonReasonOverCode() {
        let error = SettingsModelsPersonDaemon.rpcFailure(
            code: -32601,
            reason: "claude_token.no_claude",
            message: "claude not installed"
        )
        #expect(error.code == "cmux.models.claude_token.no_claude")
        #expect(error.message == "claude not installed")
    }

    @Test func rpcFailureMapsOtherErrorsAndSilence() {
        let failed = SettingsModelsPersonDaemon.rpcFailure(code: -32602, reason: nil, message: "bad params")
        #expect(failed.code == "cmux.models.failed")
        #expect(failed.message == "bad params")

        let silent = SettingsModelsPersonDaemon.rpcFailure(code: nil, reason: nil, message: nil)
        #expect(silent.code == "cmux.protocol.unavailable")
    }
}
