import Darwin
import Foundation
import Testing
@testable import CmuxNextDaemon

/// Benchmark for the full workspace registry decode on connection and reconnect.
struct WorkspaceRegistryDecodeBench {
    @Test
    func fullRegistryDecode() throws {
        for workspaceCount in [50, 500] {
            let screensPerWorkspace = 4
            let panesPerScreen = 4
            let tabsPerPane = 4
            let workspaces: [[String: Any]] = (0..<workspaceCount).map { workspace in
                let screens: [[String: Any]] = (0..<screensPerWorkspace).map { screen in
                    let screenID = workspace * screensPerWorkspace + screen + 1
                    let panes: [[String: Any]] = (0..<panesPerScreen).map { pane in
                        let paneID = screenID * panesPerScreen + pane
                        let tabs: [[String: Any]] = (0..<tabsPerPane).map { tab in
                            let surface = paneID * tabsPerPane + tab
                            return ["surface": surface, "title": "Session \(surface)"]
                        }
                        return ["id": paneID, "tabs": tabs]
                    }
                    let firstPaneID = screenID * panesPerScreen
                    return [
                        "id": screenID, "active": screen == 0, "active_pane": firstPaneID,
                        "layout_revision": screenID, "panes": panes,
                        "layout": ["type": "leaf", "pane": firstPaneID],
                    ]
                }
                return [
                    "id": workspace + 1,
                    "key": String(format: "00000000-0000-4000-8000-%012d", workspace + 1),
                    "name": "Workspace \(workspace + 1)", "screens": screens,
                ]
            }
            let payload = try JSONSerialization.data(withJSONObject: [
                "workspace_revision": 1,
                "workspaces": workspaces,
            ], options: [.sortedKeys])
            let decoder = WireCoding.decoder()
            let expectedRevisions = (1...(workspaceCount * screensPerWorkspace)).map { UInt64($0) }
            let warmTree = try decoder.decode(DaemonTree.self, from: payload)
            #expect(warmTree.workspaces.flatMap { $0.screens.compactMap(\.layoutRevision) } == expectedRevisions)
            #expect(warmTree.workspaces.count == workspaceCount)
            #expect(warmTree.workspaces.last?.screens.last?.panes.last?.tabs.count == tabsPerPane)

            for _ in 0..<4 {
                _ = try decoder.decode(DaemonTree.self, from: payload)
            }
            print("workspace_decode workspaces=\(workspaceCount) screens_per_workspace=\(screensPerWorkspace) panes_per_screen=\(panesPerScreen) tabs_per_pane=\(tabsPerPane) bytes=\(payload.count)")
            var wallSamples: [UInt64] = []
            var cpuSamples: [UInt64] = []
            for sample in 0..<25 {
                let startCPU = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                let startWall = DispatchTime.now().uptimeNanoseconds
                let tree = try decoder.decode(DaemonTree.self, from: payload)
                let wall = DispatchTime.now().uptimeNanoseconds - startWall
                let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - startCPU
                precondition(tree.workspaces.last?.screens.last?.layoutRevision == expectedRevisions.last)
                wallSamples.append(wall)
                cpuSamples.append(cpu)
                print("workspace_decode_sample workspaces=\(workspaceCount) sample=\(sample) wall_ns=\(wall) cpu_ns=\(cpu)")
            }
            wallSamples.sort()
            cpuSamples.sort()
            print("WORKSPACE_DECODE workspaces=\(workspaceCount) bytes=\(payload.count) wall_p50_ns=\(wallSamples[12]) wall_p95_ns=\(wallSamples[23]) cpu_p50_ns=\(cpuSamples[12]) cpu_p95_ns=\(cpuSamples[23])")
        }
    }
}
