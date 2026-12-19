#if DEBUG  // The performance tools exist only in DEBUG and Demo builds.
import Foundation
import Testing
@testable import CmuxMobileModel

/// Settings > Developer > Performance > Share Recording: the monitor's recording leaves the phone
/// as a file. Aziz, 2026-12-14, on a hitch a simulator did not reproduce ("In this video I Still
/// experience hitches"): the holds and their stacks were readable only in a browser on a Mac,
/// open on the phone's address while the app was in front.
@MainActor
@Suite struct PerfToolsRecordingTests {
    /// The page shares what the shell hands over, and nothing before the shell is up or while
    /// the monitor is off (the shell answers nil then).
    @Test func theRecordingIsWhatTheShellHolds() {
        let tools = PerfTools()
        #expect(tools.recording() == nil)
        let held = Data(#"{"samples":[],"events":[{"kind":"stack","value":52}]}"#.utf8)
        tools.onRecording = { held }
        #expect(tools.recording() == held)
        tools.onRecording = { nil }
        #expect(tools.recording() == nil)
    }

    /// The file says when it was taken, to the second, in the phone's own time zone: two shares
    /// a minute apart are two files, and one sits beside a screen recording of the same minute.
    @Test func theFileIsNamedByWhenItWasTaken() throws {
        let riyadh = try #require(TimeZone(identifier: "Asia/Riyadh"))
        let utc = try #require(TimeZone(identifier: "UTC"))
        // 2026-12-14 12:46:52 UTC.
        let taken = Date(timeIntervalSince1970: 1_797_252_412)
        #expect(PerfTools.recordingFileName(at: taken, timeZone: utc) == "cmux-performance-20261214-124652.json")
        #expect(PerfTools.recordingFileName(at: taken, timeZone: riyadh) == "cmux-performance-20261214-154652.json")
        #expect(PerfTools.recordingFileName(at: taken.addingTimeInterval(60), timeZone: utc) == "cmux-performance-20261214-124752.json")
    }
}
#endif
