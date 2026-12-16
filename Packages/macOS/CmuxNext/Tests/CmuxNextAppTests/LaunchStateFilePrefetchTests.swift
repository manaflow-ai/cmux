@testable import CmuxNextApp
@testable import CmuxNextBridge
import CmuxNextDaemon
@testable import CmuxNextSidebar
import CmuxNextWakeups
import Foundation
import Testing

@MainActor @Suite struct LaunchStateFilePrefetchTests {
    private static func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "launch-state-prefetch-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func sampleSidebarDocument(workspaces: Int) -> SidebarSnapshotDocument {
        let rows: [SidebarNode] = (0..<workspaces).map { i in
            var ws = SidebarWorkspace(
                id: WorkspaceID("ws-\(i)"),
                machineID: MachineID("local"),
                title: "Workspace \(i)",
                directory: "~/Projects/repo-\(i)",
                branch: "lane/feature-\(i)",
                process: "claude",
                status: "running task \(i) " + String(repeating: "a", count: 48),
                ports: "3000, 5173",
                pullRequest: "#\(50000 + i)",
                kind: .harness,
                kindBrand: "claude"
            )
            ws.notificationText = "done \(i) " + String(repeating: "b", count: 40)
            return .workspace(ws)
        }
        let section = SidebarSection(
            kind: .machine(SidebarMachine(id: MachineID("local"), name: "local", kind: .local)),
            isCollapsed: false,
            nodes: rows
        )
        let model = SidebarModel(sections: [section])
        var doc = SidebarSnapshotDocument()
        _ = doc.record(SidebarSnapshot.Source(model).snapshot, window: "win-1")
        return doc
    }

    private static func sampleKeptFaces(sessions: Int) -> KeptChatFaces {
        let faces = (0..<sessions).map { i in
            KeptChatFaces.Face(
                session: "sess-\(i)",
                title: "Chat Title \(i)",
                generatedTitle: "Generated Summary \(i) " + String(repeating: "c", count: 32),
                sessionName: "session-name-\(i)"
            )
        }
        return KeptChatFaces(localHost: "local-host", mirroredHosts: ["mirror-1"], faces: faces)
    }

    @Test func preloadedReadsMatchSynchronousReadsExactly() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sidebarURL = dir.appending(path: SidebarSnapshotFile.fileName)
        let sidebarFile = SidebarSnapshotFile(url: sidebarURL, report: { _ in })
        let expectedDoc = Self.sampleSidebarDocument(workspaces: 40)
        try sidebarFile.write(expectedDoc)

        let facesFile = try #require(KeptChatFacesFile.beside(folder: dir))
        let expectedFaces = Self.sampleKeptFaces(sessions: 40)
        let work = BackgroundWork()
        try await facesFile.write(expectedFaces, on: work)

        // Prefetch off @MainActor on BackgroundWork.
        let preloadedDoc = await sidebarFile.startLaunchRead(on: work).value
        let preloadedFaces = await KeptChatFacesFile.startLaunchRead(beside: sidebarURL, on: work).value

        // Compare preloaded vs synchronous SidebarSnapshotStore.
        let syncStore = SidebarSnapshotStore(file: sidebarFile, debounce: .seconds(3600))
        let preloadedStore = SidebarSnapshotStore(file: sidebarFile, preloaded: .some(preloadedDoc), debounce: .seconds(3600))
        #expect(preloadedStore.launchDocument == syncStore.launchDocument)
        #expect(preloadedStore.launchDocument.snapshot(for: "win-1", fallback: true)?.workspaceIDs.count == 40)

        // Compare preloaded vs synchronous KeptChatFacesFile.launch.
        let syncTurns = AgentTurnStateStore()
        let preloadedTurns = AgentTurnStateStore()
        let syncLaunch = KeptChatFacesFile.launch(beside: sidebarURL, turns: syncTurns)
        let preloadedLaunch = KeptChatFacesFile.launch(beside: sidebarURL, preloaded: .some(preloadedFaces), turns: preloadedTurns)
        #expect(preloadedLaunch.icons == syncLaunch.icons)
        #expect(preloadedTurns.localHost == syncTurns.localHost)
        #expect(preloadedTurns.mirroredHosts == syncTurns.mirroredHosts)
        for i in [0, 19, 39] {
            let sid = "sess-\(i)"
            #expect(preloadedTurns.sessions[sid]?.title == syncTurns.sessions[sid]?.title)
            #expect(preloadedTurns.sessions[sid]?.title == "Chat Title \(i)")
        }
    }

    @Test func adversarialMissingCorruptAndNilPreloadSkipsMainActorReread() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let work = BackgroundWork()

        // 1. Missing files: off-main prefetch yields nil, and `.some(nil)` avoids main-actor re-read.
        let missingSidebarURL = dir.appending(path: SidebarSnapshotFile.fileName)
        let missingSidebarFile = SidebarSnapshotFile(url: missingSidebarURL, report: { _ in })
        let missingDoc = await missingSidebarFile.startLaunchRead(on: work).value
        let missingFaces = await KeptChatFacesFile.startLaunchRead(beside: missingSidebarURL, on: work).value
        #expect(missingDoc == nil)
        #expect(missingFaces == nil)

        // Even if a file is later written to disk, passing `.some(nil)` proves no synchronous re-read happens.
        try missingSidebarFile.write(Self.sampleSidebarDocument(workspaces: 5))
        let skippedStore = SidebarSnapshotStore(file: missingSidebarFile, preloaded: .some(nil), debounce: .seconds(3600))
        #expect(skippedStore.launchDocument == SidebarSnapshotDocument())

        let facesFile = try #require(KeptChatFacesFile.beside(folder: dir))
        try await facesFile.write(Self.sampleKeptFaces(sessions: 5), on: work)
        let skippedTurns = AgentTurnStateStore()
        let skippedLaunch = KeptChatFacesFile.launch(beside: missingSidebarURL, preloaded: .some(nil), turns: skippedTurns)
        #expect(skippedLaunch.icons == .none)
        #expect(skippedTurns.sessions["sess-0"]?.title == nil)

        // 2. Corrupt JSON files return nil cleanly without crashing.
        try Data("{not-valid-json".utf8).write(to: missingSidebarURL, options: [.atomic])
        try Data("{not-valid-json".utf8).write(to: facesFile.url, options: [.atomic])
        let corruptDoc = await missingSidebarFile.startLaunchRead(on: work).value
        let corruptFaces = await KeptChatFacesFile.startLaunchRead(beside: missingSidebarURL, on: work).value
        #expect(corruptDoc == nil)
        #expect(corruptFaces == nil)
    }

    @Test func benchmarkMainActorTimePreloadedVsSynchronousLaunchReads() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let work = BackgroundWork()

        let sidebarURL = dir.appending(path: SidebarSnapshotFile.fileName)
        let sidebarFile = SidebarSnapshotFile(url: sidebarURL, report: { _ in })
        try sidebarFile.write(Self.sampleSidebarDocument(workspaces: 150))
        let facesFile = try #require(KeptChatFacesFile.beside(folder: dir))
        try await facesFile.write(Self.sampleKeptFaces(sessions: 150), on: work)

        // Pre-warm off-main tasks (modeling main() overlap with AppKit/cloudEnvironment before AppServices.init).
        let preloadedDoc = await sidebarFile.startLaunchRead(on: work).value
        let preloadedFaces = await KeptChatFacesFile.startLaunchRead(beside: sidebarURL, on: work).value
        #expect(preloadedDoc != nil && preloadedFaces != nil)

        let iterations = 15
        let clock = ContinuousClock()

        let syncElapsed = clock.measure {
            for _ in 0..<iterations {
                let s = SidebarSnapshotStore(file: sidebarFile, debounce: .seconds(3600))
                let t = AgentTurnStateStore()
                let l = KeptChatFacesFile.launch(beside: sidebarURL, turns: t)
                #expect(s.launchDocument.snapshot(for: "win-1", fallback: true)?.workspaceIDs.count == 150)
                #expect(l.file != nil)
            }
        }

        let preloadedElapsed = clock.measure {
            for _ in 0..<iterations {
                let s = SidebarSnapshotStore(file: sidebarFile, preloaded: .some(preloadedDoc), debounce: .seconds(3600))
                let t = AgentTurnStateStore()
                let l = KeptChatFacesFile.launch(beside: sidebarURL, preloaded: .some(preloadedFaces), turns: t)
                #expect(s.launchDocument.snapshot(for: "win-1", fallback: true)?.workspaceIDs.count == 150)
                #expect(l.file != nil)
            }
        }

        let toMs: (Duration) -> Double = { Double($0.components.seconds) * 1000.0 + Double($0.components.attoseconds) / 1e15 }
        let syncMs = toMs(syncElapsed) / Double(iterations)
        let preloadedMs = toMs(preloadedElapsed) / Double(iterations)
        let speedup = syncMs / max(preloadedMs, 0.0001)
        print(String(format: "BENCH LaunchStateFilePrefetch(ws=150,sess=150): sync=%.3fms preloaded=%.3fms speedup=%.2fx", syncMs, preloadedMs, speedup))
        #expect(preloadedMs < syncMs)
    }
}
