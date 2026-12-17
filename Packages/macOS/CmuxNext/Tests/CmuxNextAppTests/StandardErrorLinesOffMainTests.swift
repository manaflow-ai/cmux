import AppKit
@testable import CmuxNextApp
import CmuxNextCompat
import CmuxNextControl
import CmuxNextFocus
import CmuxNextTestSupport
import Foundation
import Testing

/// The stressed sidebar-scroll benchmark's 205 ms stall in `write(2)` under `NotificationCenterService.note`: the app
/// wrote a line to standard error on the main thread for each notification, turn end and workspace switch, and waited
/// whenever the file or pipe behind its output did. Each test gives one of those call sites a full pipe that nobody
/// reads (`UnreadPipe`), where a write on the caller's thread never returns, and reads the lines back afterwards: the
/// probes that read the app's output log still find them, in order.
@MainActor @Suite struct StandardErrorLinesOffMainTests {
    /// How long the main actor may spend on 1,000 calls: 0.25 ms a call, where one write that waited for the reader
    /// takes the 2 s until `readAnyway` lets it go.
    static let limit = Duration.milliseconds(250)

    /// Services whose lines for standard error go to `output`, as the app's go to its one writer (`AppEnvironment.output`).
    static func services(output: OutputLines) -> AppServices {
        _ = NSApplication.shared
        var environment = AppEnvironment.current([:])
        environment.output = output
        return AppServices(environment: environment)
    }

    @Test func aNotificationNoteNeverWaitsForStandardErrorsReader() async throws {
        let pipe = try UnreadPipe()
        pipe.fill()
        let output = OutputLines(descriptor: pipe.writer)
        let services = Self.services(output: output)
        let service = NotificationCenterService()
        service.services = services
        let rescue = pipe.readAnyway(after: 2)
        let spent = ContinuousClock().measure {
            for index in 0..<1_000 { service.note("arrived \(index)") }
        }
        rescue.cancel()
        #expect(spent < Self.limit, "1,000 notes took the main actor \(spent): a write waited for standard error's reader")
        print("standard error lines: 1,000 notification notes behind a full pipe nobody reads, main actor \(spent)")
        // The in-memory log is what it was: the newest 64 lines.
        #expect(service.log == (936..<1_000).map { "arrived \($0)" })
        #expect(output.counts.waiting == 1_000)
        #expect(pipe.lines(1_000) == (0..<1_000).map { "notification note: arrived \($0)" })
        await pipe.close { await output.settled() }
    }

    @Test func aWorkspaceSwitchNeverWaitsForStandardErrorsReader() async throws {
        let pipe = try UnreadPipe()
        pipe.fill()
        let output = OutputLines(descriptor: pipe.writer)
        let state = WindowState(focusInput: FocusInput(), output: output)
        state.shownVia = "reveal"
        let rescue = pipe.readAnyway(after: 2)
        let spent = ContinuousClock().measure {
            for index in 0..<1_000 { state.workspaceID = "w\(index)" }
        }
        rescue.cancel()
        #expect(spent < Self.limit, "1,000 switches took the main actor \(spent): a write waited for standard error's reader")
        print("standard error lines: 1,000 workspace switches behind a full pipe nobody reads, main actor \(spent)")
        #expect(state.workspaceID == "w999")
        // A set to the workspace already shown writes no line, as before.
        state.workspaceID = "w999"
        #expect(output.counts.waiting == 1_000)
        let lines = pipe.lines(1_000)
        #expect(lines.first == "notification reveal: window \(state.id) workspace nil -> w0 via reveal")
        #expect(Array(lines.dropFirst()) == (1..<1_000).map { "notification reveal: window \(state.id) workspace w\($0 - 1) -> w\($0) via set" })
        await pipe.close { await output.settled() }
    }

    /// The quit's `output` step (`QuitCoordinator.complete`): the same limiter call, with a shorter limit.
    @Test func aQuitWritesTheWaitingLinesAndGoesOnPastItsLimitWhenTheReaderStopped() async throws {
        let pipe = try UnreadPipe()
        let output = OutputLines(descriptor: pipe.writer)
        var marks: [String] = []
        let steps = QuitStepLimiter(mark: { marks.append($0) })
        // A reader that reads: the step ends once the lines are written.
        for index in 0..<100 { output.write("last \(index)") }
        let wrote = await steps.run("output", limit: .seconds(30)) { await output.settled() }
        #expect(wrote)
        #expect(output.counts.written == 100)
        #expect(pipe.lines(100) == (0..<100).map { "last \($0)" })
        // A reader that stopped: the quit goes on at the limit, and the lines are there for a reader that comes back.
        pipe.fill()
        let rescue = pipe.readAnyway(after: 2)
        for index in 0..<100 { output.write("late \(index)") }
        rescue.cancel()
        let clock = ContinuousClock()
        let start = clock.now
        let wroteLate = await steps.run("output", limit: .milliseconds(50)) { await output.settled() }
        let waited = clock.now - start
        #expect(!wroteLate)
        #expect(waited < .seconds(1), "the quit waited \(waited) for standard error's reader, past its 50 ms limit")
        #expect(marks == ["quit.output", "quit.output.limit"])
        #expect(output.counts.waiting == 100)
        #expect(pipe.lines(100) == (0..<100).map { "late \($0)" })
        await pipe.close { await output.settled() }
    }
}
