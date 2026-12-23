import AppKit
import CmuxNextBridge
import CmuxNextCompat
import CmuxNextDaemon
@testable import CmuxNextTerminal
import CmuxNextWakeupsTestSupport
import Foundation
import Testing

/// Panes whose terminal the daemon had already closed re-attached for good (Aziz's NIGHTLY, 2026-12-06: the
/// app had stopped hearing the daemon's events, so it never learned the tabs were closed). The daemon refused
/// every attach at once with "unknown surface", the view took that for an attach that may work later, and the
/// pane said "Still starting. The session is not answering." or "Disconnected: could not attach" while it
/// asked again every few seconds.
///
/// The daemon's refusal now has a code (`surface.not_found`). On it the view stops asking and says the
/// terminal was closed; any other failure (a daemon that restarts, a timeout, a refusal with no code) is
/// retried as before.
///
/// test-category: guard why=a definite attach refusal must end the retries, and a transient one must not
struct TerminalClosedSurfaceAttachTests {
    typealias Machine = TerminalAttachMachine<Int>

    private static let closed = TerminalLinkStatus.disconnected(.terminalClosed, reconnecting: false)

    /// The attempt the effects open, by itself (after a backoff) or at once.
    private func opened(_ effects: [Machine.Effect]) -> Int? {
        for effect in effects {
            switch effect {
            case .open(let attempt, _), .openAfterBackoff(let attempt, _, _): return attempt
            default: continue
            }
        }
        return nil
    }

    /// The pane of the report: a new pane (`creating`) whose terminal the daemon no longer has.
    @Test func aRefusedAttachEndsTheRetriesAndSaysTheTerminalWasClosed() throws {
        var machine = Machine(initialSize: CellSize(cols: 80, rows: 24), visible: true, restoring: false, creating: true)
        let attempt = try #require(opened(machine.reduce(.start)))
        #expect(machine.status == .starting)
        _ = machine.reduce(.input(Data("ls\r".utf8)))

        let effects = machine.reduce(.openRefused(attempt: attempt))
        #expect(opened(effects) == nil, "the view asked again for a terminal the daemon said does not exist")
        #expect(effects == [.status(Self.closed)])
        #expect(machine.phase == .gone)
        #expect(machine.queuedInput.isEmpty && machine.droppedInputBytes == 3, "keys for a closed terminal stayed queued")

        // Nothing the person does in the pane asks again, and its keys go nowhere.
        for event in [Machine.Event.focused, .input(Data("x".utf8)), .visibility(false), .visibility(true),
                      .takeOver(setLatest: false), .resize(TerminalSizeReport(grid: CellSize(cols: 90, rows: 30))), .processExited] {
            #expect(machine.reduce(event) == [], "\(event) made a closed terminal's view act")
            #expect(machine.phase == .gone && machine.status == Self.closed)
        }
        // A late answer of the refused attempt changes nothing.
        #expect(machine.reduce(.openFailed(attempt: attempt)) == [])
        #expect(machine.reduce(.openRefused(attempt: attempt)) == [])

        // Close Tab ends it as any view.
        #expect(machine.reduce(.close) == [.finish])
        #expect(machine.isClosed)
    }

    /// A restored view and a view that was live end the same way.
    @Test func aRestoredAndALiveViewStopToo() throws {
        var restored = Machine(initialSize: CellSize(cols: 80, rows: 24), visible: true, restoring: true)
        let first = try #require(opened(restored.reduce(.start)))
        #expect(restored.status == .restoring)
        #expect(restored.reduce(.openRefused(attempt: first)) == [.status(Self.closed)])

        var live = Machine(initialSize: CellSize(cols: 80, rows: 24), visible: true)
        let attempt = try #require(opened(live.reduce(.start)))
        _ = live.reduce(.opened(7, attempt: attempt))
        _ = live.reduce(.replayDelivered(7))
        // Its stream ends (the tab closed); the re-attach is refused.
        let again = try #require(opened(live.reduce(.ended(7, .surfaceGone))))
        #expect(opened(live.reduce(.openRefused(attempt: again))) == nil)
        #expect(live.phase == .gone && live.status == Self.closed)
    }

    /// Only the App's word that the terminal or the connection is back asks once more: one attach, at once, no backoff.
    @Test func theAppReportingTheConnectionBackAsksOnce() throws {
        var machine = Machine(initialSize: CellSize(cols: 80, rows: 24), visible: true)
        let attempt = try #require(opened(machine.reduce(.start)))
        _ = machine.reduce(.openRefused(attempt: attempt))

        let effects = machine.reduce(.reconnect)
        let again = try #require(opened(effects), "the connection came back and the view did not ask")
        #expect(effects.contains(.open(attempt: again, size: TerminalSizeReport(grid: CellSize(cols: 80, rows: 24)))), "it waited out a backoff")
        // Still closed: one more refusal, and it stops again.
        #expect(opened(machine.reduce(.openRefused(attempt: again))) == nil)
        #expect(machine.phase == .gone && machine.status == Self.closed)

        // The terminal is there again (another daemon answers): the view goes live.
        let third = try #require(opened(machine.reduce(.processRevived)))
        _ = machine.reduce(.opened(9, attempt: third))
        _ = machine.reduce(.replayDelivered(9))
        #expect(machine.liveLink == 9 && machine.status == .connected)
    }

    /// The App already said the process ended: the view shows that, as it did.
    @Test func aViewToldItsProcessEndedStaysExited() throws {
        var machine = Machine(initialSize: CellSize(cols: 80, rows: 24), visible: true)
        let attempt = try #require(opened(machine.reduce(.start)))
        _ = machine.reduce(.processExited)
        _ = machine.reduce(.openRefused(attempt: attempt))
        #expect(machine.phase == .exited && machine.status == .exited)
    }

    /// A failure that may pass keeps today's retries: the same words, then "could not attach", never `gone`.
    @Test func aTransientFailureStillRetries() throws {
        var machine = Machine(initialSize: CellSize(cols: 80, rows: 24), visible: true, restoring: false, creating: true)
        var attempt = try #require(opened(machine.reduce(.start)))
        for failure in 1...20 {
            attempt = try #require(opened(machine.reduce(.openFailed(attempt: attempt))), "failure \(failure) ended the retries")
            #expect(machine.phase != .gone)
            if failure <= Machine.quietReconnects { #expect(machine.status == .starting, "failure \(failure): \(machine.status)") }
        }
        #expect(machine.status == .disconnected(.attachFailed, reconnecting: false))
    }

    // MARK: The driver, from the daemon's answer

    /// The daemon's `surface.not_found` reaches the machine as a refusal: one open, then nothing.
    @Test(.timeLimit(.minutes(1)))
    func theDaemonsNotFoundAnswerOpensOnce() async {
        let opens = OpenCounter()
        let driver = TerminalAttachDriver<NeverLink>(
            initialSize: CellSize(cols: 80, rows: 24), creating: true,
            opener: { _ in
                _ = opens.next()
                throw DaemonError.command(cmd: "attach-surface", message: "unknown surface 41", code: DaemonError.surfaceNotFoundCode)
            })
        driver.start()
        var statuses: [TerminalLinkStatus] = []
        while statuses.last != Self.closed, let step = await driver.nextStep() {
            if case .status(let status) = step { statuses.append(status) }
        }
        #expect(statuses == [.starting, Self.closed])
        #expect(driver.machine.phase == .gone)
        driver.focused()
        driver.input(Data("x".utf8))
        driver.setVisible(false)
        driver.setVisible(true)
        #expect(driver.machine.phase == .gone, "a key, focus or showing the pane started another attach")
        #expect(opens.count == 1)
        driver.close()
    }

    /// Every other failure of the open is retried: a refusal with no code (an older daemon, a tab whose shell can
    /// start again), a lost connection and a missed deadline.
    @Test(.timeLimit(.minutes(1)), arguments: [
        DaemonError.command(cmd: "attach-surface", message: "unknown surface 41", code: nil),
        DaemonError.command(cmd: "attach-surface", message: "attachment_terminal_mismatch", code: nil),
        DaemonError.connectFailed(path: "/tmp/none.sock", errno: ECONNREFUSED),
        DaemonError.connectionClosed(reason: "daemon restarting"),
        DaemonError.timedOut("attach-surface"),
    ])
    func aFailureThatMayPassIsRetried(_ failure: DaemonError) async {
        let (calls, called) = AsyncStream<Int>.makeStream()
        let opens = OpenCounter()
        let driver = TerminalAttachDriver<NeverLink>(
            initialSize: CellSize(cols: 80, rows: 24),
            opener: { _ in
                called.yield(opens.next())
                throw failure
            })
        driver.start()
        // The App's backoff is not under test: the default waits nothing, so the retries follow at once.
        for await count in calls where count >= 4 { break }
        #expect(driver.machine.phase != .gone, "\(failure) ended the retries")
        driver.close()
        called.finish()
    }
}

/// How many times the driver's opener ran.
nonisolated private final class OpenCounter: Sendable {
    // A lock: the opener runs on the driver's attempt tasks.
    private let opens = Mutex(0)

    func next() -> Int { opens.withLock { $0 += 1; return $0 } }
    var count: Int { opens.withLock { $0 } }
}

/// The driver's link type for opens that never succeed.
nonisolated private final class NeverLink: TerminalAttachLink {
    let events = AsyncStream<TerminalChannelEvent> { $0.finish() }
    func sendInput(_ data: Data) {}
    func resendCellPixels() {}
    func sendResize(_ report: TerminalSizeReport) {}
    func sendClaim(reporting size: TerminalSizeReport) {}
    func sendTakeOver(reporting size: TerminalSizeReport, setLatest: Bool) {}
    func sendHidden(_ hidden: Bool) {}
    func sendSnapshotRequest(reason: SnapshotRequestReason) {}
    func detachNow() {}
}

/// What the pane says: the truth, at once, with nothing that offers or promises a retry.
@MainActor @Suite struct TerminalClosedSurfaceLabelTests {
    private static let closed = TerminalConnectionStatus.disconnected(.terminalClosed, reconnecting: false)

    @Test func theLabelSaysTheTerminalWasClosedAtOnce() async throws {
        let text = try #require(TerminalStatusBanner.text(for: Self.closed))
        #expect(text == "This terminal was closed")
        #expect(text != TerminalStatusBanner.overdueText(for: .starting))
        #expect(text != TerminalStatusBanner.text(for: .disconnected(.attachFailed, reconnecting: false)))
        #expect(!text.contains("retrying"), "the label promises a retry that never comes: \(text)")
        // While the App's one more attach runs (`reconnecting`) the words stay.
        #expect(TerminalStatusBanner.text(for: .disconnected(.terminalClosed, reconnecting: true)) == text)
        // A final state: no reveal delay, no later "still starting" words, no Retry.
        #expect(TerminalStatusBanner.revealDelay(for: Self.closed, stall: nil) == nil)
        #expect(TerminalStatusBanner.overdueText(for: Self.closed) == nil)
        #expect(!TerminalRetryButton.shows(Self.closed))

        // In the pane: a view that said "Starting…" changes to the words with no wait on its clock.
        let host = TerminalHostView(clock: ManualClock())
        host.showStatus(.starting)
        host.showStatus(Self.closed)
        var turns = 0
        while host.statusText != text, turns < 10_000 { await Task.yield(); turns += 1 }
        #expect(host.statusText == text, "the pane shows \(host.statusText ?? "nothing")")
        #expect(host.startingCloseTitle == nil)
    }

    /// A failed attach that may pass says what it said, and still offers Retry.
    @Test func theTransientLabelsAreUnchanged() {
        #expect(TerminalStatusBanner.text(for: .disconnected(.attachFailed, reconnecting: true)) == nil)
        #expect(TerminalStatusBanner.text(for: .disconnected(.attachFailed, reconnecting: false))?
            .hasPrefix("Disconnected: could not attach") == true)
        #expect(TerminalRetryButton.shows(.disconnected(.attachFailed, reconnecting: false)))
    }
}
