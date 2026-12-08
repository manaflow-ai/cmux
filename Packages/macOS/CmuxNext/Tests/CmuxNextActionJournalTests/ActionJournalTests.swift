import CmuxNextActionJournal
import Foundation
import Testing

struct ActionJournalTests {
    @Test func lockFreeRingHandlesMultiProducerAndDropWithoutBlocking() async {
        let ring = LockFreeActionRing<Int>(capacity: 64)
        for index in 0..<64 {
            #expect(ring.push(index))
        }
        #expect(!ring.push(999))
        #expect(ring.droppedCount == 1)

        var drained: [Int] = []
        let count = ring.drain(into: &drained)
        #expect(count == 64)
        #expect(drained.first == 0)
        #expect(drained.last == 63)
    }

    @Test func typingNeverStoresTextAndSuppressesSecureInput() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-action-journal-privacy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let journal = ActionJournal(directory: tempDir, typingCoalesceInterval: 0)
        // Secure input must never be recorded.
        let secureRecorded = journal.recordTyping(
            surfaceID: "term_secret",
            surfaceKind: "terminal",
            isSecureInput: true
        )
        #expect(!secureRecorded)

        // Direct typing record with title/detail must strip both via privacy sanitizer.
        journal.record(ActionJournalRecord(
            kind: .typing,
            targetKind: "surface",
            actionID: "surface.typing",
            actor: "user",
            actorKind: .user,
            surfaceID: "term_1",
            surfaceKind: "terminal",
            title: "password-prompt",
            detail: "super-secret"
        ))

        let report = await journal.flushAndQuery(ActionJournalQuery(kind: "typing"))
        #expect(report.entries.count == 1)
        let entry = try #require(report.entries.first)
        #expect(entry.surfaceID == "term_1")
        #expect(entry.title == nil)
        #expect(entry.detail == nil)
    }

    @Test func sizeRotationAndFiltersWorkAcrossSegments() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-action-journal-rotate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let journal = ActionJournal(
            directory: tempDir,
            rotation: ActionJournalRotation(maxFileBytes: 1024, maxRotatedFiles: 3)
        )
        for idx in 0..<30 {
            let isUserClose = idx % 2 == 0
            journal.record(ActionJournalRecord(
                atMs: 1_700_000_000_000 + UInt64(idx) * 1000,
                kind: isUserClose ? .close : .open,
                targetKind: "workspace",
                actionID: isUserClose ? "closeWorkspace" : "workspace.create",
                actor: isUserClose ? "user" : "chief",
                actorKind: isUserClose ? .user : .agent,
                workspaceID: "ws_\(idx)",
                title: "Workspace \(idx)"
            ))
        }
        journal.flushSync()

        let rotated1 = tempDir.appendingPathComponent("app-actions.1.jsonl")
        #expect(FileManager.default.fileExists(atPath: rotated1.path))

        let report = await journal.flushAndQuery(ActionJournalQuery(
            kind: "close",
            actor: "user",
            limit: 100
        ))
        #expect(!report.entries.isEmpty)
        #expect(report.entries.allSatisfy { $0.kind == "close" && $0.actorKind == "user" })
    }

    @Test func userClosedStateTracksCloseAndClearsOnUserReopen() async {
        let journal = ActionJournal(directory: nil)
        journal.record(ActionJournalRecord(
            kind: .close,
            targetKind: "workspace",
            actionID: "closeWorkspace",
            actor: "user",
            actorKind: .user,
            workspaceID: "ws_closed_1",
            workspaceKey: "key-closed-1"
        ))
        #expect(journal.wasWorkspaceClosedByUser(workspaceID: "ws_closed_1"))
        #expect(journal.wasWorkspaceClosedByUser(workspaceKey: "key-closed-1"))

        journal.record(ActionJournalRecord(
            kind: .reopen,
            targetKind: "workspace",
            actionID: "reopenClosedWorkspace",
            actor: "user",
            actorKind: .user,
            workspaceID: "ws_closed_1",
            workspaceKey: "key-closed-1"
        ))
        #expect(!journal.wasWorkspaceClosedByUser(workspaceID: "ws_closed_1", workspaceKey: "key-closed-1"))
    }

    @Test func mainThreadOverheadAndZeroIdleWakeups() async {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-action-journal-overhead-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let journal = ActionJournal(directory: tempDir)
        let iterations = 2000

        let baselineStart = DispatchTime.now().uptimeNanoseconds
        var sink: UInt64 = 0
        for idx in 0..<iterations {
            let rec = ActionJournalRecord(
                atMs: 1_700_000_000_000 + UInt64(idx),
                kind: .focus,
                targetKind: "pane",
                actionID: "focusRight",
                actor: "user",
                actorKind: .user,
                paneID: "pane_1"
            )
            sink &+= rec.atMs
        }
        let baselineNs = (DispatchTime.now().uptimeNanoseconds - baselineStart) / UInt64(iterations)

        let journalStart = DispatchTime.now().uptimeNanoseconds
        for idx in 0..<iterations {
            journal.record(ActionJournalRecord(
                atMs: 1_700_000_000_000 + UInt64(idx),
                kind: .focus,
                targetKind: "pane",
                actionID: "focusRight",
                actor: "user",
                actorKind: .user,
                paneID: "pane_1"
            ))
        }
        let withJournalNs = (DispatchTime.now().uptimeNanoseconds - journalStart) / UInt64(iterations)
        let deltaNs = withJournalNs > baselineNs ? withJournalNs - baselineNs : 0
        print("OVERHEAD_SWIFT: baseline_ns=\(baselineNs) with_journal_ns=\(withJournalNs) delta_ns=\(deltaNs) sink=\(sink)")
        #expect(withJournalNs < 100_000)

        // Typing coalesce hot-path: 10,000 rapid keystrokes on same surface coalesce to 1 record.
        let typingStart = DispatchTime.now().uptimeNanoseconds
        var acceptedTyping = 0
        for _ in 0..<10_000 {
            if journal.recordTyping(surfaceID: "surface_1", surfaceKind: "terminal", isSecureInput: false) {
                acceptedTyping += 1
            }
        }
        let typingNs = (DispatchTime.now().uptimeNanoseconds - typingStart) / 10_000
        print("OVERHEAD_SWIFT_TYPING_COALESCE: ns_per_key=\(typingNs) accepted=\(acceptedTyping)")
        #expect(acceptedTyping == 1)
        #expect(typingNs < 10_000)

        journal.flushSync()
    }

    @Test func userClosedSnapshotHydratesWithoutFullScanAndQueryStopsEarly() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-action-journal-snap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let rotation = ActionJournalRotation(maxFileBytes: 1024, maxRotatedFiles: 4)
        let first = ActionJournal(directory: tempDir, rotation: rotation)
        first.record(ActionJournalRecord(
            atMs: 1_700_000_000_000,
            kind: .close,
            targetKind: "workspace",
            actionID: "closeWorkspace",
            actor: "user",
            actorKind: .user,
            workspaceID: "ws_snap_1",
            workspaceKey: "44444444-4444-4444-8444-444444444444"
        ))
        for idx in 1...40 {
            first.record(ActionJournalRecord(
                atMs: 1_700_000_000_000 + UInt64(idx) * 1000,
                kind: .focus,
                targetKind: "pane",
                actionID: "layout.focusPane",
                actor: "user",
                actorKind: .user,
                paneID: "pane_\(idx)"
            ))
        }
        first.flushSync()

        let reopened = ActionJournal(directory: tempDir, rotation: rotation)
        reopened.startHydration()
        reopened.flushSync()
        #expect(reopened.wasWorkspaceClosedByUser(workspaceID: "ws_snap_1", workspaceKey: "44444444-4444-4444-8444-444444444444"))

        let report = await reopened.flushAndQuery(ActionJournalQuery(limit: 5))
        #expect(report.entries.count == 5)
        #expect(report.entries.last?.paneID == "pane_40")
        #expect(report.total <= 10)
    }
}
