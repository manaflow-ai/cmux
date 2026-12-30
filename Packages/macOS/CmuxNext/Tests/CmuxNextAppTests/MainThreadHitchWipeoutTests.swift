@testable import CmuxNextFilePages
import AppKit
@testable import CmuxNextApp
import CmuxNextAppCore
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextFiles
import Foundation
import os
import Testing

@MainActor
struct MainThreadHitchWipeoutTests {
    @Test func browserDownloadRowEventViewRetainsVisibleRectTrackingAreaAcrossUpdates() throws {
        _ = NSApplication.shared
        let view = BrowserDownloadRowEventView(frame: NSRect(x: 0, y: 0, width: 280, height: 44))
        view.updateTrackingAreas()
        let first = try #require(view.trackingAreas.first { $0.owner === view })
        #expect(first.options == [.mouseEnteredAndExited, .activeAlways, .inVisibleRect, .assumeInside])

        for step in 1...6 {
            view.frame = NSRect(x: 0, y: 0, width: 280 + CGFloat(step * 8), height: 44)
            view.updateTrackingAreas()
            let owned = view.trackingAreas.filter { $0.owner === view }
            #expect(owned.count == 1)
            #expect(owned.first === first)
        }

        // Removing the area externally triggers recreation on the next pass.
        view.removeTrackingArea(first)
        view.updateTrackingAreas()
        let recreated = try #require(view.trackingAreas.first { $0.owner === view })
        #expect(recreated !== first)
    }

    @Test func groupCloseCleanupRunAllRunsConcurrentlyWithoutHeadOfLineBlocking() async {
        var fastDeleted = false
        var slowFinished = false
        let stuck = GroupCloseCleanup(WorkspaceGroupID("stuck"), home: .init(
            exists: { true },
            isEmptyUnpinned: { false },
            delete: { false },
            history: { [] }
        ))
        let ready = GroupCloseCleanup(WorkspaceGroupID("ready"), home: .init(
            exists: { true },
            isEmptyUnpinned: { true },
            delete: {
                fastDeleted = true
                return true
            },
            history: { [] }
        ))

        let batch = Task {
            await GroupCloseCleanup.runAll([stuck, ready], limit: .seconds(5))
            slowFinished = true
        }
        // `ready` must delete immediately even though `stuck` is waiting on its 5 s settle limit.
        let deadline = ContinuousClock().now + .seconds(1)
        while !fastDeleted && ContinuousClock().now < deadline {
            await Task.yield()
        }
        #expect(fastDeleted)
        #expect(!slowFinished)
        _ = await stuck.undo(limit: .milliseconds(50))
        await batch.value
    }

    @Test func fileQuitDocumentFlushesMultiplePagesConcurrentlyAndHonorsTimeout() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "fqd-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "notes.md", directoryHint: .notDirectory)
        try Data("before".utf8).write(to: file)
        let drafts = RecoveryDraftStore(directory: dir.appending(path: "drafts", directoryHint: .isDirectory))
        let doc = FileQuitDocument(url: file, drafts: drafts, writable: { true }, pageFlushTimeout: .milliseconds(80))
        // The page read the file before it edited. With no hash the edit is a new file's, and saving over this one is a conflict.
        _ = doc.edited(text: "after", baseHash: FileDocument().hash(Data("before".utf8)))

        let firstCalled = OSAllocatedUnfairLock(initialState: false)
        let secondCalled = OSAllocatedUnfairLock(initialState: false)
        _ = doc.addFlusher {
            firstCalled.withLock { $0 = true }
            return true
        }
        _ = doc.addFlusher {
            secondCalled.withLock { $0 = true }
            // Simulate a wedged page that exceeds pageFlushTimeout.
            try? await Task.sleep(for: .seconds(5))
            return true
        }

        let start = ContinuousClock().now
        try await doc.flushForQuit()
        let elapsed = start.duration(to: ContinuousClock().now)
        #expect(firstCalled.withLock { $0 })
        #expect(secondCalled.withLock { $0 })
        #expect(elapsed < .seconds(2))
        #expect(!doc.hasUnsavedChanges)
        #expect(try String(contentsOf: file, encoding: .utf8) == "after")
    }
}
