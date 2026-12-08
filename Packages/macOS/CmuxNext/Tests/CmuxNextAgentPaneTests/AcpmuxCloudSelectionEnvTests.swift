import CmuxNextAgentPane
import Testing

struct AcpmuxCloudSelectionEnvTests {
    @Test func forwardsResolvedCloudSelectionKeysAndDropsUnrelatedOrEmptyOnes() {
        let filtered = AcpmuxEnvironment.cloudSelectionEnvironment(from: [
            "CMUX_PLATFORM_ORIGIN": "https://platform.cmux.dev",
            "CMUX_NEXT_CLOUD_BACKEND": "https://cloud-api.cmux.dev",
            "CMUX_NEXT_CLOUD_ENV": "prod",
            "CMUX_NEXT_CLOUD_RUNTIME": "1",
            "TERM": "xterm-256color",
        ])
        #expect(filtered == [
            "CMUX_PLATFORM_ORIGIN": "https://platform.cmux.dev",
            "CMUX_NEXT_CLOUD_BACKEND": "https://cloud-api.cmux.dev",
            "CMUX_NEXT_CLOUD_ENV": "prod",
        ])
        #expect(AcpmuxEnvironment.cloudSelectionEnvironment(from: [
            "CMUX_PLATFORM_ORIGIN": "",
            "CMUX_NEXT_CLOUD_ENV": "",
        ]).isEmpty)
    }
}
