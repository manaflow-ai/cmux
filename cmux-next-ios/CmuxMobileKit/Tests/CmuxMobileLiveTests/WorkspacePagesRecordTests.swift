import Foundation
import Testing
@testable import CmuxMobileLive

/// The record of which Macs page their list (`WorkspacePagesRecord`): a coordinator given its own
/// never reads or writes the app's, the app's keys are the ones it always had, and two lines
/// noting at once lose neither's entry.
@Suite struct WorkspacePagesRecordTests {
    /// A record in a defaults suite of its own, removed after `body`.
    func withRecord(_ body: (WorkspacePagesRecord, UserDefaults) throws -> Void) throws {
        let suite = "cmux-mobile-pages-record-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(WorkspacePagesRecord(defaults), defaults)
    }

    @Test func aRecordOfItsOwnNeverReadsOrWritesTheApps() throws {
        let macID = "pages-record-\(UUID().uuidString)"
        defer { WorkspaceSync.forgetPages(macID: macID) }
        try withRecord { record, _ in
            // The app's record says this Mac does not page (another coordinator's bind).
            WorkspaceSync.notePages(false, macID: macID)
            #expect(!WorkspaceSync.listsFirstPage(macID))
            #expect(WorkspaceSync.listsFirstPage(macID, in: record), "a Mac this record never saw is asked a first page")
            #expect(!WorkspaceSync.pagedBefore(macID, in: record))
            // This record's Mac pages and makes snapshots: the app's hears nothing of it.
            WorkspaceSync.notePages(true, macID: macID, in: record)
            WorkspaceSync.noteSnapshots(true, macID: macID, in: record)
            #expect(WorkspaceSync.pagedBefore(macID, in: record) && WorkspaceSync.snapshotsFirstPage(macID, in: record))
            #expect(!WorkspaceSync.pagedBefore(macID) && !WorkspaceSync.snapshotsFirstPage(macID) && !WorkspaceSync.listsFirstPage(macID))
            WorkspaceSync.forgetPages(macID: macID, in: record)
            #expect(!WorkspaceSync.pagedBefore(macID, in: record) && !WorkspaceSync.snapshotsFirstPage(macID, in: record))
        }
    }

    /// The keys and their shape on disk are the app's own (a launch after an update reads what the
    /// one before wrote).
    @Test func theRecordIsKeptUnderTheSameKeys() throws {
        try withRecord { record, defaults in
            WorkspaceSync.notePages(true, macID: "a", in: record)
            WorkspaceSync.notePages(false, macID: "b", in: record)
            WorkspaceSync.noteSnapshots(true, macID: "a", in: record)
            #expect(defaults.stringArray(forKey: "cmuxMobile.workspaces.pagedMacs") == ["a"])
            #expect(defaults.stringArray(forKey: "cmuxMobile.workspaces.unpagedMacs") == ["b"])
            #expect(defaults.stringArray(forKey: "cmuxMobile.workspaces.snapshotMacs") == ["a"])
            WorkspaceSync.forgetAllPages(in: record)
            #expect(defaults.stringArray(forKey: "cmuxMobile.workspaces.pagedMacs") == nil)
            #expect(defaults.stringArray(forKey: "cmuxMobile.workspaces.unpagedMacs") == nil)
            #expect(defaults.stringArray(forKey: "cmuxMobile.workspaces.snapshotMacs") == nil)
        }
    }

    /// Each note reads the array, changes it and writes it back: two at once wrote over each
    /// other's entry before one writer at a time (`WorkspaceSync.pagesLock`).
    @Test func notesMadeAtOnceAllStay() throws {
        try withRecord { record, defaults in
            let macs = (0..<48).map { "mac-\($0)" }
            for round in 0..<20 {
                WorkspaceSync.forgetAllPages(in: record)
                DispatchQueue.concurrentPerform(iterations: macs.count) { index in
                    WorkspaceSync.notePages(true, macID: macs[index], in: record)
                }
                let kept = Set(defaults.stringArray(forKey: WorkspaceSync.pagedMacsKey) ?? [])
                #expect(kept == Set(macs), "round \(round): \(macs.count - kept.count) notes were written over")
            }
        }
    }
}
