#if os(iOS)
import CmuxConversationCore
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileChief

/// The main thread's running time while the Mac's pages are read: a time, so it runs alone
/// (`CMUX_KIT_MEASURED_ALONE=1`, scripts/ci/ios_kit_measured_alone.py). Beside the kit's other
/// @MainActor suites the main thread's time is theirs too: 54 ms for 20 pages against 47 ms to
/// decode one. Where the pages decode is counted in every run, in
/// `aFirstVisitChangesOnlyTheMessagesWhoseBytesArrive`.
extension ChiefDevicePageRefreshTests {
    @Test(.timeLimit(.minutes(3)),
          .enabled(if: ProcessInfo.processInfo.environment["CMUX_KIT_MEASURED_ALONE"] == "1",
                   "times the main thread while pages decode: runs alone, CMUX_KIT_MEASURED_ALONE=1"))
    func twentyPagesCostTheMainThreadLessThanOneCostsToDecode() async throws {
        let disk = ChiefAttachmentDiskTests.Disk()
        let folder = FileManager.default.temporaryDirectory.appending(path: "chief-device-page-\(UUID().uuidString)")
        defer {
            disk.remove()
            try? FileManager.default.removeItem(at: folder)
        }
        let transcripts = ConversationTranscriptCache(directory: folder, writeDelay: .milliseconds(0))
        transcripts.activate(account: "acct_1")
        let mac = ScriptedChiefMac([(true, ScriptedChiefMac.report)])
        _ = Self.seed(mac.daemon, count: 530)
        let counts = Counts()
        let phone = try await Self.open(mac, transcripts: transcripts, kept: disk.launch(), counts: counts)
        defer { phone.session.store.stop() }
        try await Self.settle(mac, counts)
        try await Self.expectTwentyPagesCostTheMainThreadLessThanOneDecode(phone)
    }
}
#endif
