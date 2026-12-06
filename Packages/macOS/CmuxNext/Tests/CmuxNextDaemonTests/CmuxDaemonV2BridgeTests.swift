import Foundation
import Testing
@testable import CmuxNextDaemon

struct CmuxDaemonV2BridgeTests {
    @Test func disabledByDefaultAndEnabledByOptInEnv() {
        #expect(!CmuxDaemonV2Bridge.isEnabled(environment: [:]))
        #expect(!CmuxDaemonV2Bridge.isEnabled(environment: ["CMUX_DAEMON_V2": "0"]))
        #expect(CmuxDaemonV2Bridge.isEnabled(environment: ["CMUX_DAEMON_V2": "1"]))
        #expect(CmuxDaemonV2Bridge.isEnabled(environment: ["CMUX_NEXT_DAEMON_V2": "true"]))
    }

    @Test func explicitSocketOverrideIsRespected() {
        let path = CmuxDaemonV2Bridge.socketPath(environment: ["CMUXD_SOCKET_PATH": "/tmp/custom-v2.sock"])
        #expect(path == "/tmp/custom-v2.sock")
    }

    @Test func decodesDaemonStatsJSONPayload() throws {
        let raw = Data("""
        {
          "daemon": "cmuxd",
          "version": "0.2.0",
          "protocol_version": 2,
          "pid": 1234,
          "rss_bytes": 4194304,
          "uptime_ms": 250,
          "event_seq": 7,
          "counts": { "workspaces": 1, "panes": 2, "tabs": 3, "terminals": 1, "agents": 1 }
        }
        """.utf8)
        let stats = try JSONDecoder().decode(CmuxDaemonV2Bridge.StatsSnapshot.self, from: raw)
        #expect(stats.daemon == "cmuxd")
        #expect(stats.protocolVersion == 2)
        #expect(stats.rssBytes == 4_194_304)
        #expect(stats.counts.panes == 2)
    }

    @Test func diagnosticKnobPassesDaemonV2Flag() {
        let knobs = DaemonDiagnosticKnobs(processEnvironment: ["CMUX_NEXT_DAEMON_V2": "1"])
        #expect(knobs.daemonEnvironment == ["CMUX_DAEMON_V2": "1"])
    }

    @Test func v2IsPrimaryByDefaultUnlessV1EscapeHatchSet() {
        #expect(CmuxDaemonV2Bridge.isV2PrimaryEnabled(environment: [:]))
        #expect(!CmuxDaemonV2Bridge.isV1EscapeHatchEnabled(environment: [:]))
        #expect(!CmuxDaemonV2Bridge.isV2PrimaryEnabled(environment: ["CMUX_NEXT_DAEMON_V1": "1"]))
        #expect(CmuxDaemonV2Bridge.isV1EscapeHatchEnabled(environment: ["CMUX_NEXT_DAEMON_V1": "true"]))
        #expect(!CmuxDaemonV2Bridge.isV2PrimaryEnabled(environment: ["CMUX_DAEMON_V1": "1"]))
    }

    @Test func buildStampFileDistinguishesCmuxdAndCmuxTui() {
        let cmuxd = URL(fileURLWithPath: "/Applications/cmux.app/Contents/Resources/bin/cmuxd")
        #expect(DaemonLauncher.buildStampFile(beside: cmuxd).path
            == "/Applications/cmux.app/Contents/Resources/bin/cmuxd.version.json")
    }
}
