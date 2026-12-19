import CmuxNextRemoteLayerPane
import Foundation
import Testing

/// The doctor report is deliberately data-first so every check can be exercised
/// with stand-in helper observations without creating an AppKit window.
struct RemoteLayerHelperDoctorTests {
    private let checkNames = ["signature", "seal", "stated_access", "launch", "handshake", "ping", "drawing",
                              "resize_fences", "focus_activation", "idle_resources", "quit"]

    @Test func everyDoctorCheckCarriesARepairHintWhenItFails() {
        let checks = checkNames.map {
            RemoteLayerHelperDoctorCheck(name: $0, passed: false, detail: "stand-in failure", hint: "stand-in fix")
        }
        let report = RemoteLayerHelperDoctorReport(path: "/stand-in/Helper.app", checks: checks)
        #expect(!report.passed)
        #expect(report.checks.count == checkNames.count)
        #expect(report.checks.allSatisfy { !$0.passed && $0.hint == "stand-in fix" })
    }

    @Test func aPassingStandInReportIsMachineReadable() throws {
        let report = RemoteLayerHelperDoctorReport(
            path: "/stand-in/Helper.app",
            checks: checkNames.map { RemoteLayerHelperDoctorCheck(name: $0, passed: true, detail: "ok") })
        #expect(report.passed)
        let data = try JSONEncoder().encode(report)
        let decoded = try JSONDecoder().decode(RemoteLayerHelperDoctorReport.self, from: data)
        #expect(decoded == report)
    }

    @Test func eachStandInFailureChangesTheOverallResult() {
        for failed in checkNames {
            let checks = checkNames.map {
                RemoteLayerHelperDoctorCheck(name: $0, passed: $0 != failed, detail: $0 == failed ? "failed" : "ok",
                                             hint: $0 == failed ? "fix \(failed)" : nil)
            }
            let report = RemoteLayerHelperDoctorReport(path: "/stand-in/Helper.app", checks: checks)
            #expect(!report.passed, "\(failed) must fail the stand-in helper")
            #expect(report.checks.first(where: { $0.name == failed })?.hint == "fix \(failed)")
        }
    }
}
