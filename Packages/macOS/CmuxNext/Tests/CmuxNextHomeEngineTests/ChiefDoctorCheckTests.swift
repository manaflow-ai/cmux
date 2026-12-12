@testable import CmuxNextHomeEngine
import CmuxNextSettings
import Testing

/// The Chief card checks a new harness with the doctor, which speaks ACP to the command; Codex's
/// app-server is run through acpmux's bridge, so the doctor's session/new always failed and every
/// switch to Codex reverted. A protocol mismatch alone passes when acpmux's own probe found no
/// error; any other failure, or a failed probe, still does not.
@Suite struct ChiefDoctorCheckTests {
    static let mismatch: JSONValue = ["ok": false, "steps": [
        ["name": "launch", "ok": true, "status": "pass"],
        ["name": "session", "ok": false, "status": "fail", "reason": "harness_protocol_mismatch"],
    ]]

    @Test func codexsAppServerPassesOnItsProbe() {
        let probed: JSONValue = ["argv": ["/usr/local/bin/codex", "app-server"]]
        #expect(ChiefDoctorCheck.passed(Self.mismatch, profile: probed))
        #expect(!ChiefDoctorCheck.passed(Self.mismatch, profile: ["argv": ["codex", "app-server"], "probeError": "not signed in"]))
        #expect(!ChiefDoctorCheck.passed(Self.mismatch, profile: nil))
        #expect(ChiefDoctorCheck.passed(["ok": true, "steps": []], profile: nil))
        // The card reads the report's `ok`: the mismatch passes there too, its steps unchanged.
        let shown = ChiefDoctorCheck.report(Self.mismatch, profile: probed)
        #expect(shown["ok"]?.boolValue == true)
        #expect(shown["steps"] == Self.mismatch["steps"])
    }

    @Test func anyOtherFailureStillFails() {
        let signedOut: JSONValue = ["ok": false, "steps": [
            ["name": "session", "ok": false, "status": "fail", "detail": "UniiChat: not signed in"],
        ]]
        #expect(!ChiefDoctorCheck.passed(signedOut, profile: ["argv": ["acpmux", "uniichat-agent"]]))
        #expect(ChiefDoctorCheck.report(signedOut, profile: ["argv": ["acpmux", "uniichat-agent"]]) == signedOut)
    }
}
