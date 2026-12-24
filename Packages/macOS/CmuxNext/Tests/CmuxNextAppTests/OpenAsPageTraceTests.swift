import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDaemon
import Foundation
import Testing

/// THROWAWAY: runs Open as Page at a swept delay after Edit Source's editor first shows, and says
/// which step lost the open. Never merge.
@MainActor @Suite(.serialized, .enabled(if: SameTreeDaemonBinary.url != nil))
struct OpenAsPageTraceTests {
    typealias F = FileSourceSwitchTests
    static let delays = [0, 0, 0, 0, 0, 1, 2, 4, 6, 8, 10, 12, 15, 18, 22, 26, 30, 35, 40, 45, 50, 60, 75, 100, 150, 300]

    @Test func sweep() async throws {
        var lost: [String] = []
        for (index, delay) in Self.delays.enumerated() {
            var trace: [String] = []
            let start = ContinuousClock.now
            OpenPageTrace.sink = { trace.append("\(start.duration(to: .now)) \($0)") }
            defer { OpenPageTrace.sink = nil }
            var outcome = "not reached"
            try await PasswordManagerRouteTests.withApp { services, _ in
                let folder = try F.folder()
                defer { try? FileManager.default.removeItem(at: folder) }
                let file = try F.write("index.html", in: folder, "<h1>round trip</h1>\n")
                let pane = try F.pane(services)
                _ = services.registry.perform("file.open", invocation: ActionInvocation(
                    target: ActionTargetRef(kind: .pane, id: pane.paneKey), arguments: ["path": .string(file.path)], origin: .cli))
                try await PasswordManagerRouteTests.until({ F.browserTab(showing: file, services) != nil })
                let page = try #require(F.browserTab(showing: file, services)).id
                trace.append("\(start.duration(to: .now)) == edit source")
                _ = F.run("browser.editSource", onTab: page, services)
                let limit = ContinuousClock.now + .seconds(20)
                while F.pageTab(showing: file, in: services.viewers.editorPages, services) == nil, ContinuousClock.now < limit {
                    try await Task.sleep(for: .microseconds(200))
                }
                if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
                let source = try #require(F.pageTab(showing: file, in: services.viewers.editorPages, services))
                let count = { services.daemon.store.workspaces.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs).count }
                let before = count()
                trace.append("\(start.duration(to: .now)) == open as page, before=\(before) \(F.openState(source: source, page: page, refusals: [], services))")
                _ = F.run("file.openAsPage", onTab: source, services)
                let end = ContinuousClock.now + .seconds(8)
                var most = before
                while count() <= before, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(2)); most = max(most, count()) }
                outcome = "\(count() > before ? "OPENED" : "LOST") before=\(before) after=\(count()) most=\(most)"
                trace.append("\(start.duration(to: .now)) == \(outcome) \(F.openState(source: source, page: page, refusals: [], services))")
            }
            if !outcome.hasPrefix("OPENED") { lost.append("#\(index) \(delay)ms \(outcome)") }
            print("TRACE #\(index) delay=\(delay)ms \(outcome)")
            for line in trace { print("TRACE #\(index)   \(line)") }
        }
        #expect(lost.isEmpty, "lost: \(lost)")
    }
}
