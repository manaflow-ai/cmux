#if os(iOS)
import Foundation
import Testing
@testable import CmuxMobileResources

/// The real readings, on the iOS simulator or a phone: each one is a system call, so the test
/// checks they answer with plausible numbers rather than a value.
@MainActor @Suite struct SystemResourceProbeTests {
    @Test func theProbeReadsThisProcess() {
        let probe = SystemResourceProbe(memoryWarnings: { 3 }, includesDiskSpace: false)
        let first = probe.sample()
        let ballast = [UInt8](repeating: 7, count: 64 * 1_048_576)
        let second = probe.sample()
        #expect(first.footprintMB > 5 && first.footprintMB < 16_384)
        #expect(second.uptimeS >= first.uptimeS)
        #expect(second.footprintMB > first.footprintMB + 32, "64 MiB of touched memory shows in phys_footprint")
        #expect(ballast.count == 64 * 1_048_576)
        #expect(first.memoryWarnings == 3)
        #expect((first.cpuTimeS ?? -1) > 0)
    }

    /// The free-space reading is file-system work (37 to 57 ms on an iPhone 16 Plus, 2026-12-11): the
    /// sample that asks for it does not wait for it, the reading runs away from the main thread, and
    /// a later sample carries it.
    @Test(.timeLimit(.minutes(1))) func freeDiskSpaceIsReadAwayFromTheMainThread() async {
        let (threads, said) = AsyncStream<Bool>.makeStream()
        let probe = SystemResourceProbe(memoryWarnings: { 0 }, includesDiskSpace: true) {
            said.yield(pthread_main_np() != 0)
            return SystemResourceProbe.systemDiskFreeMB()
        }
        #expect(probe.sample().diskFreeMB == nil, "the sample that starts the reading does not wait for it")
        var heard = threads.makeAsyncIterator()
        #expect(await heard.next() == false, "the reading ran on the main thread")
        await probe.diskRead?.value
        #expect((probe.sample().diskFreeMB ?? 0) > 0)
    }

    /// The probe the app makes: its reading is the system's own.
    @Test(.timeLimit(.minutes(1))) func theSystemsFreeSpaceArrivesInALaterSample() async {
        let probe = SystemResourceProbe(memoryWarnings: { 0 }, includesDiskSpace: true)
        _ = probe.sample()
        await probe.diskRead?.value
        #expect((probe.sample().diskFreeMB ?? 0) > 0)
    }

    @Test func diskSpaceIsNotReadUnlessAsked() {
        let probe = SystemResourceProbe(memoryWarnings: { 0 }, includesDiskSpace: false)
        #expect(probe.sample().diskFreeMB == nil)
        #expect(probe.diskRead == nil, "no reading was started")
    }

    @Test func cpuTimeGrowsWithWork() {
        let probe = SystemResourceProbe(memoryWarnings: { 0 }, includesDiskSpace: false)
        let before = probe.sample().cpuTimeS ?? 0
        var sum = 0.0
        for index in 0..<30_000_000 { sum += Double(index).squareRoot() }
        let after = probe.sample().cpuTimeS ?? 0
        #expect(sum > 0)
        #expect(after > before)
    }
}
#endif
