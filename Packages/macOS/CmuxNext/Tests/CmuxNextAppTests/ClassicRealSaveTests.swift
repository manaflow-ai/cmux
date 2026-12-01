import AppKit
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextOnboarding
import Foundation
import Testing

/// A save classic cmux 0.65.2.2 wrote itself, after its own CLI built the workspaces on a fleet Mac
/// (cmux-tui/crates/cmux-classic-import/tests/fixtures), imported end to end on the real daemon.
@MainActor @Suite(.serialized, .timeLimit(.minutes(5)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct ClassicRealSaveTests {
    @Test func aSaveClassic0652WroteComesOverWhole() async throws {
        var repo = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { repo.deleteLastPathComponent() }
        let fixture = repo.appendingPathComponent("cmux-tui/crates/cmux-classic-import/tests/fixtures/classic-0.65.2-session.json")
        let mac = try ClassicUpgradeSimulator.Mac()
        let files = FileManager.default
        for folder in ["projects/api", "projects/web", "projects/grid/top-left", "projects/grid/top-right",
                       "projects/grid/bottom-left", "projects/grid/bottom-right"] {
            try files.createDirectory(atPath: "\(mac.home)/\(folder)", withIntermediateDirectories: true)
        }
        try Data("# API notes\n\nFrom classic.\n".utf8).write(to: URL(fileURLWithPath: "\(mac.home)/projects/api/NOTES.md"))
        try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="))
            .write(to: URL(fileURLWithPath: "\(mac.home)/projects/api/diagram.png"))
        let saved = try String(contentsOf: fixture, encoding: .utf8).replacingOccurrences(of: "/Users/person", with: mac.home)
        try Data(saved.utf8).write(to: mac.session(), options: .atomic)

        let sim = try ClassicUpgradeSimulator(mac: mac)
        let launch = await sim.launch()
        #expect(launch.failure == nil, "\(String(describing: launch.failure))")
        await sim.settle()

        let store = sim.services.daemon.store
        let names = Set(sim.made().values.map(\.name))
        #expect(names.isSuperset(of: ["Parity", "Missing folder", "Odd grid", "Web", "API"]), "\(names.sorted())")
        let workspace = try #require(store.workspaces.first { $0.name == "Parity" }, "\(store.workspaces.map(\.name))")
        #expect(workspace.workspaceDescription == "Ship the importer: every tab comes over")
        #expect(workspace.taskStatus == .review)
        #expect(workspace.pinned)
        #expect(workspace.color == ClassicImportColor.palette("#FF6B6B"), "\(String(describing: workspace.color))")
        let screen = try #require(workspace.screens.first)
        let panes = screen.layout.paneIDs.compactMap { screen.pane($0) }
        try #require(panes.count == 2, "\(panes.map { $0.tabs.map(\.kind) })")
        let (left, right) = (panes[0], panes[1])
        #expect(left.tabs.map(\.kind) == [.pty, .browser, .pty], "\(left.tabs.map(\.kind))")
        #expect(left.tabs.map(\.pinned) == [true, false, false], "\(left.tabs.map(\.pinned))")
        // A terminal, NOTES.md as its markdown page (classic's selection) and the picture's preview.
        let described = right.tabs.map { "\($0.kind) \(String(describing: $0.pageRoute)) \(String(describing: $0.url))" }
        try #require(right.tabs.count == 3, "\(described)")
        #expect(right.tabs[0].kind == .pty, "\(described)")
        #expect(right.tabs[1].page != nil && right.tabs[1].pageRoute?.hasSuffix("NOTES.md") == true, "\(described)")
        #expect(right.tabs[2].kind == .browser && right.tabs[2].url?.hasSuffix("diagram.png") == true, "\(described)")
        for window in sim.services.windows.controllers {
            #expect(window.state.selection.selection(in: left.id) == left.tabs[2].id)
            #expect(window.state.selection.selection(in: right.id) == right.tabs[1].id)
            #expect(window.state.selection.focusedPane(in: workspace.id) == right.id)
        }
        #expect(sim.made().values.first { $0.name == "Odd grid" }?.panes == [1, 1, 1, 1])
        let web = sim.made().values.first { $0.name == "Web" }
        #expect(web?.group != nil && web?.group == sim.made().values.first { $0.name == "API" }?.group, "\(String(describing: web))")
        await sim.shutdown()
    }
}
