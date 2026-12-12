import Foundation
import Testing
@testable import CmuxMobileLive

/// The list's first page is read once (2026-12-11). A setup is sent before the Mac says what it
/// serves, so it asked for a plain first page, and a Mac that cuts its pages from a snapshot was
/// then asked for the snapshot's first page again on the list's own channel: the same 64 KiB
/// twice. To a Mac that made snapshots at its last setup the setup now asks for the snapshot's
/// first page, and the read goes on from it. Any other Mac is asked as before.
@Suite(.serialized) struct WorkspaceFirstSnapshotTests {
    typealias Daemon = WholeListResumeLaneTests.WindowDaemon

    private func setupParams(known: Bool, snapshot: Bool) -> Data {
        WholeListSnapshotTests.json(WorkspaceSync.firstPageParams(known: known, snapshot: snapshot))
    }

    /// The setup's page is a snapshot's first: every page after is asked on from it, and no first
    /// page is asked again.
    @Test func aSetupThatAskedTheSnapshotIsNotAskedItsFirstPageAgain() async throws {
        let daemon = Daemon(total: 203) { _ in 12 }
        let first = await daemon.answer(setupParams(known: true, snapshot: true))
        let before = daemon.requests.count
        let reply = try await WorkspaceSync.wholeList(
            params: WholeListSnapshotTests.json(["known": [String: Any]()]), pages: true, snapshots: true, first: first,
            macID: "mac", window: 4
        ) { await daemon.answer($0) }
        #expect(WholeListSnapshotTests.ids(reply) == Array(0..<203))
        let asked = Array(daemon.requests[before...])
        #expect(asked.filter { $0["snapshot"] as? Bool == true }.isEmpty)
        #expect(asked.filter { $0["after"] == nil && $0["since"] == nil }.isEmpty)
        #expect(asked.first?["snapshot"] as? String == "s1")
    }

    /// A Mac not known to make snapshots (seen for the first time, or an older build): the setup's
    /// page is a plain one, and the snapshot's first page is asked once, as before.
    @Test func aPlainSetupPageStillStartsTheSnapshot() async throws {
        let daemon = Daemon(total: 203) { _ in 12 }
        var plain = (try JSONSerialization.jsonObject(with: await daemon.answer(setupParams(known: true, snapshot: false))))
            as? [String: Any] ?? [:]
        var data = plain["data"] as? [String: Any] ?? [:]
        data.removeValue(forKey: "snapshot")
        plain["data"] = data
        let first = try JSONSerialization.data(withJSONObject: plain)
        let before = daemon.requests.count
        let reply = try await WorkspaceSync.wholeList(
            params: WholeListSnapshotTests.json(["known": [String: Any]()]), pages: true, snapshots: true, first: first,
            macID: "mac", window: 4
        ) { await daemon.answer($0) }
        #expect(WholeListSnapshotTests.ids(reply) == Array(0..<203))
        #expect(daemon.requests[before...].filter { $0["snapshot"] as? Bool == true }.count == 1)
    }

    /// A snapshot the Mac dropped between the setup and the list's channel starts the read over,
    /// once, and the list is whole.
    @Test func aSetupSnapshotTheMacDroppedStartsOver() async throws {
        let daemon = Daemon(total: 203) { _ in 12 }
        let first = await daemon.answer(setupParams(known: true, snapshot: true))
        daemon.holdsSnapshot = false
        let before = daemon.requests.count
        let reply = try await WorkspaceSync.wholeList(
            params: WholeListSnapshotTests.json(["known": [String: Any]()]), pages: true, snapshots: true, first: first,
            macID: "mac", window: 1
        ) { params in
            let asked = (try? JSONSerialization.jsonObject(with: params)) as? [String: Any] ?? [:]
            if asked["snapshot"] as? Bool == true { daemon.holdsSnapshot = true }
            return await daemon.answer(params)
        }
        #expect(WholeListSnapshotTests.ids(reply) == Array(0..<203))
        #expect(daemon.requests[before...].filter { $0["snapshot"] as? Bool == true }.count == 1)
    }

    /// Only a Mac that paged and made snapshots at its last setup is asked for one in the setup:
    /// an older daemon refuses a field it does not know.
    @Test func onlyAMacKnownToMakeSnapshotsIsAskedForOneInTheSetup() {
        let macID = "first-snapshot-\(UUID().uuidString)"
        defer { WorkspaceSync.forgetPages(macID: macID) }
        #expect(!WorkspaceSync.snapshotsBefore(macID))
        WorkspaceSync.noteSnapshots(true, macID: macID)
        #expect(!WorkspaceSync.snapshotsBefore(macID), "a Mac not known to page takes neither field")
        WorkspaceSync.notePages(true, macID: macID)
        #expect(WorkspaceSync.snapshotsBefore(macID))
        WorkspaceSync.noteSnapshots(false, macID: macID)
        #expect(!WorkspaceSync.snapshotsBefore(macID), "a Mac that makes none now is asked as before")
        WorkspaceSync.noteSnapshots(true, macID: macID)
        WorkspaceSync.forgetPages(macID: macID)
        #expect(!WorkspaceSync.snapshotsBefore(macID))

        let asked = WorkspaceSync.firstPageParams(known: true, snapshot: true)
        #expect(asked["snapshot"] as? Bool == true && asked["known"] != nil && asked["limit"] != nil)
        #expect(WorkspaceSync.firstPageParams(known: true)["snapshot"] == nil)
        #expect(WorkspaceSync.firstPageParams(known: false, snapshot: true)["snapshot"] == nil)
        #expect(WorkspaceSync.firstPageParams(known: false).keys.sorted() == ["limit"])
    }
}
