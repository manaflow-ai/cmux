@testable import CmuxNextApp
import CmuxNextSettings
import Testing

/// The Chief card's check of a harness it switches to (`doctorChiefBackend`).
@Suite struct ChiefDoctorCheckTests {
    /// The Chief card checks a new harness with the doctor, which speaks ACP to the command; Codex's
    /// app-server is run through acpmux's bridge, so the doctor's session/new always failed and every
    /// switch to Codex reverted. A protocol mismatch alone passes when acpmux's own probe found no
    /// error; any other failure, or a failed probe, still does not.
    @Test func codexsAppServerPassesTheChiefCheckOnItsProbe() {
        let mismatch: JSONValue = ["ok": false, "steps": [
            ["name": "launch", "ok": true, "status": "pass"],
            ["name": "session", "ok": false, "status": "fail", "reason": "harness_protocol_mismatch"],
        ]]
        let probed: JSONValue = ["argv": ["/usr/local/bin/codex", "app-server"]]
        #expect(AgentHarnessCenter.chiefCheckPassed(mismatch, profile: probed))
        #expect(!AgentHarnessCenter.chiefCheckPassed(mismatch, profile: ["argv": ["codex", "app-server"], "probeError": "not signed in"]))
        #expect(!AgentHarnessCenter.chiefCheckPassed(mismatch, profile: nil))
        let signedOut: JSONValue = ["ok": false, "steps": [
            ["name": "session", "ok": false, "status": "fail", "detail": "UniiChat: not signed in"],
        ]]
        #expect(!AgentHarnessCenter.chiefCheckPassed(signedOut, profile: ["argv": ["acpmux", "uniichat-agent"]]))
        #expect(AgentHarnessCenter.chiefCheckPassed(["ok": true, "steps": []], profile: nil))
        // The card reads the report's `ok`: the mismatch passes there too, its steps unchanged.
        let shown = AgentHarnessCenter.chiefDoctorReport(mismatch, profile: probed)
        #expect(shown["ok"]?.boolValue == true)
        #expect(shown["steps"] == mismatch["steps"])
        #expect(AgentHarnessCenter.chiefDoctorReport(signedOut, profile: nil)["ok"]?.boolValue == false)
    }
}
