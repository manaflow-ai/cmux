import CmuxNextCompat
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A quit deadline that ends the process while state files still save names them (no content) and
/// records them; the next launch takes the record once, and a lost unsent draft earns a notice (R9
/// review of cmux#28275). No clock decides these tests: the deadline's end is called directly while a
/// save is held.
@Suite(.serialized)
@MainActor
struct AgentPaneStateLossTests {
    @Test func theDeadlineRecordsTheFilesStillSavingAndTheNextLaunchTakesThem() async throws {
        let directory = try AgentPaneStateFileTests.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = AgentPaneStateFiles()
        let drafts = files.at(directory.appending(path: AgentUnsentDrafts.fileName))
        let release = AgentPaneStateFileTests.holdQueue(drafts)
        defer { release.signal() }
        drafts.write { Data("draft".utf8) }
        let loss = AgentPaneStateLoss(directory: directory)
        let ended = Mutex(false)
        loss.deadlineEnd(files: files, end: { ended.withLock { $0 = true } })()
        #expect(ended.withLock { $0 }, "the deadline's end did not end")
        let names = await loss.take()
        #expect(names == [AgentUnsentDrafts.fileName], "the record named \(names)")
        #expect(AgentPaneStateLoss.notices(for: names, pairedSealCleared: false).count == 1, "a lost unsent draft shows no notice")
        #expect(await loss.take() == names, "a second read in one launch got other names")
        #expect(await AgentPaneStateLoss(directory: directory).take().isEmpty, "the launch after it took the record again")
    }

    /// cmux#85350: the deadline's record write waited on a stalled disk (another process's APFS clone held every
    /// write 40 s), so the deadline that should end a hung quit never did. Its end runs after `recordLimit` even
    /// while the record cannot be made (a deadline that waits for it does not return within 10 s).
    @Test func theDeadlineEndsEvenWhenItsRecordIsStuck() async throws {
        let directory = try AgentPaneStateFileTests.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = DispatchSemaphore(value: 0)
        defer { disk.signal() }
        let loss = AgentPaneStateLoss(directory: directory)
        let ended = Mutex(false)
        let deadlineEnd = loss.deadlineEnd(files: AgentPaneStateFiles(), alsoCutOff: {
            // concurrency-allow: test seam on the record's own thread; stands in for a record write stuck on the disk.
            disk.wait()
            return [AgentPaneStateLoss.pairedPhonesFileName]
        }, end: { ended.withLock { $0 = true } })
        // As the quit deadline runs it: on its own thread, never the main actor.
        #expect(await returnsOnItsOwnThread(within: .seconds(10)) { deadlineEnd() }, "the deadline waited for a record stuck on the disk")
        #expect(ended.withLock { $0 })
    }

    /// The limit never drops a record the next launch's trust needs: with a paired-phones save in flight, a removed
    /// phone could count again without its marker or record, so the end waits for them as it did before the limit.
    @Test func aPairedPhonesSaveInFlightStillWaitsForItsRecord() async throws {
        let directory = try AgentPaneStateFileTests.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let disk = DispatchSemaphore(value: 0)
        let loss = AgentPaneStateLoss(directory: directory)
        let ended = Mutex(false)
        let deadlineEnd = loss.deadlineEnd(files: AgentPaneStateFiles(), alsoCutOff: {
            // concurrency-allow: test seam on the record's own thread; stands in for a marker write stuck on the disk.
            disk.wait()
            return [AgentPaneStateLoss.pairedPhonesFileName]
        }, holdsTrust: { true }, recordLimit: .milliseconds(50), end: { ended.withLock { $0 = true } })
        let (returned, signal) = AsyncStream<Void>.makeStream()
        Thread {
            deadlineEnd()
            signal.finish()
        }.start()
        // Well past the limit: the end still waits for the record.
        try await Task.sleep(for: .milliseconds(500))
        #expect(!ended.withLock { $0 }, "the deadline ended without the paired phones' record")
        disk.signal()
        for await _ in returned {}
        #expect(ended.withLock { $0 })
        #expect(await loss.take() == [AgentPaneStateLoss.pairedPhonesFileName])
    }

    @Test func aQuitWithNothingStillSavingRecordsNothing() async throws {
        let directory = try AgentPaneStateFileTests.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = AgentPaneStateFiles()
        let drafts = files.at(directory.appending(path: AgentUnsentDrafts.fileName))
        drafts.write { Data("draft".utf8) }
        await files.drained()
        let loss = AgentPaneStateLoss(directory: directory)
        loss.deadlineEnd(files: files, end: {})()
        #expect(await loss.take().isEmpty)
    }

    /// The paired phones' list a deadline cut off is named beside the agent panes' files, and the next
    /// launch tells the person to pair again only when it cleared the seal.
    @Test func aCutOffPairedListIsRecordedAndTold() async throws {
        let directory = try AgentPaneStateFileTests.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let loss = AgentPaneStateLoss(directory: directory)
        loss.deadlineEnd(files: AgentPaneStateFiles(), alsoCutOff: { [AgentPaneStateLoss.pairedPhonesFileName] }, end: {})()
        let names = await loss.take()
        #expect(names == [AgentPaneStateLoss.pairedPhonesFileName], "the record named \(names)")
        #expect(AgentPaneStateLoss.notices(for: names, pairedSealCleared: true).count == 1, "a cleared paired seal shows no notice")
        #expect(AgentPaneStateLoss.notices(for: names, pairedSealCleared: false).isEmpty, "the pair-again notice shows while the seal still stands")
    }

    /// The paired list's check (on its own queue) and the notice read the record once between them, in
    /// either order, so neither misses it.
    @Test func thePairedCheckAndTheNoticeShareOneReadOfTheRecord() async throws {
        let directory = try AgentPaneStateFileTests.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        AgentPaneStateLoss(directory: directory).deadlineEnd(files: AgentPaneStateFiles(), alsoCutOff: { [AgentPaneStateLoss.pairedPhonesFileName] }, end: {})()
        let launch = AgentPaneStateLoss(directory: directory)
        let names = await launch.take()
        #expect(names == [AgentPaneStateLoss.pairedPhonesFileName])
        #expect(launch.lastQuitCutOffPairedPhones(), "the paired check missed the record the notice read first")
    }

    /// The record's names as they are on disk (no reader object, which would change it).
    static func onDisk(_ directory: URL) -> [String] {
        (try? Data(contentsOf: directory.appending(path: AgentPaneStateLoss.fileName)))
            .flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
    }

    /// The record may be the only copy of a cut-off paired save: after the launch reads it, it keeps
    /// naming the paired list (and only it: a lost draft is told once), a quit deadline in that run keeps
    /// the name beside its own, and only the paired list's settling removes it.
    @Test func theRecordKeepsNamingACutOffPairedListUntilItIsSettled() async throws {
        let directory = try AgentPaneStateFileTests.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let drafts = AgentUnsentDrafts.fileName, paired = AgentPaneStateLoss.pairedPhonesFileName
        AgentPaneStateLoss(directory: directory).deadlineEnd(files: AgentPaneStateFiles(), alsoCutOff: { [drafts, paired] }, end: {})()
        let launch = AgentPaneStateLoss(directory: directory)
        #expect(await launch.take() == [drafts, paired])
        #expect(Self.onDisk(directory) == [paired], "after the launch read it, the record names \(Self.onDisk(directory))")
        launch.deadlineEnd(files: AgentPaneStateFiles(), alsoCutOff: { [drafts] }, end: {})()
        #expect(Self.onDisk(directory) == [drafts, paired], "a quit deadline in that run dropped the paired name: \(Self.onDisk(directory))")
        launch.pairedCutOffSettled()
        #expect(Self.onDisk(directory) == [drafts], "settling left the record as \(Self.onDisk(directory))")
    }

    @Test func aLostScrollPlaceShowsNoNotice() {
        #expect(AgentPaneStateLoss.notices(for: [AgentPaneScrollAnchors.fileName], pairedSealCleared: false).isEmpty)
    }
}

/// Runs `work` on a thread of its own (as the quit deadline runs its end), and answers whether it returned within
/// `limit`. Nothing blocks a Swift concurrency thread: a `work` that never returns fails the test in `limit`, and its
/// thread is let go by the test's own cleanup.
nonisolated func returnsOnItsOwnThread(within limit: Duration, _ work: @escaping @Sendable () -> Void) async -> Bool {
    let (done, finish) = AsyncStream<Void>.makeStream()
    Thread {
        work()
        finish.yield()
        finish.finish()
    }.start()
    return await withTaskGroup(of: Bool.self) { group in
        group.addTask {
            for await _ in done { return true }
            return false
        }
        group.addTask {
            try? await Task.sleep(for: limit)
            return false
        }
        let first = await group.next() ?? false
        group.cancelAll()
        return first
    }
}
