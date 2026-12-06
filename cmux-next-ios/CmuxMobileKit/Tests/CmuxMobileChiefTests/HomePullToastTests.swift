#if os(iOS)
@testable import CmuxMobileDesign
import CmuxMobileSupport
import Testing
import UIKit
@testable import CmuxMobileChief

/// Home's connection toast once a pull's wheel has gone at its deadline with the read still out
/// (2026-12-06). The wheel goes `ListPullToRefresh.longestHoldAfterLift` after the lift whatever the read
/// does (#75406); Home counted the pull as running until its read answered, so its toast stayed silent
/// (or stayed on what it said before the pull) for as long as the read hung. Home now reads the wheel
/// (`ListPullToRefresh.onRefreshingChanged`, ConversationsHome's `pulling`): while it shows, a pull's
/// retry adds no toast (#74996); once it has gone, the toast is the one a retry with no pull shows.
///
/// Both tests time the wheel's deadline on the wall clock, so they run only in a run of their own
/// (`CMUX_KIT_MEASURED_ALONE=1`: each simulator run of the kit runs them after the rest, alone, through
/// scripts/ci/ios_kit_measured_alone.py). Beside the other `@MainActor` suites of CmuxMobileChiefTests, their work
/// held the main thread past the bound: the 0.6 s wheel ended 1.78 s in, against a bound of 1.6 s, in two whole
/// kits, while the same test over a dropped link passed (T54). No bound changes.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["CMUX_KIT_MEASURED_ALONE"] == "1",
                             "times the wheel's deadline on the wall clock: runs alone, CMUX_KIT_MEASURED_ALONE=1"))
struct HomePullToastTests {
    /// A read that answers when the test says.
    @MainActor
    final class Gate {
        private(set) var started = 0
        private var continuation: CheckedContinuation<Void, Never>?

        func run() async {
            started += 1
            await withCheckedContinuation { continuation = $0 }
        }

        func finish() {
            continuation?.resume()
            continuation = nil
        }
    }

    /// What ConversationsHome holds for the toast: `pulling` from the wheel, the retries running, one
    /// retry at a time (`retryHome`).
    @MainActor
    final class Home {
        var pulling = false
        var retries = 0
        let run = HomeRetryRun()
        /// The toast at each moment the wheel ended.
        var atTheWheelsEnd: [HomeToast?] = []

        func toast(linkDown: Bool) -> HomeToast? {
            let status = HomeConnectionStatus.make(linkDown: linkDown, macOnline: true, failed: false,
                                                   retrying: retries > 0, macName: "Studio")
            return HomeToast.make(status: status, keptRowsShow: true, pulling: pulling)
        }
    }

    private func until(_ done: () -> Bool) async {
        let deadline = CACurrentMediaTime() + 5
        while !done(), CACurrentMediaTime() < deadline { try? await Task.sleep(for: .milliseconds(5)) } // test: polls the condition
    }

    /// On a live list and over a dropped link: the toast while the wheel turns, after the wheel has gone at
    /// its deadline with the read still out, and after the read answers.
    @Test(arguments: [false, true])
    func afterTheDeadlineTheToastIsTheOneAReadWithNoPullShows(linkDown: Bool) async throws {
        let gate = Gate()
        let home = Home()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let list = UIScrollView(frame: root.view.bounds)
        list.contentInsetAdjustmentBehavior = .never
        list.contentSize = CGSize(width: 402, height: 4000)
        root.view.addSubview(list)
        let longest = 0.6
        let control = ListPullToRefresh(scrollView: list, pacer: RefreshPacer(minimum: .zero), armed: nil,
                                        hold: .milliseconds(100), longest: .milliseconds(600)) {
            // Home's pull: its retry, with a read that never answers until the gate opens.
            home.retries += 1
            await home.run.run { await gate.run() }
            home.retries -= 1
        }
        // ConversationsHome: `.cmuxMobileListPullToRefresh(refreshing: { pulling = $0 })`.
        control.onRefreshingChanged = { home.pulling = $0 }
        defer { control.detach() }

        // VoiceOver's refresh: the wheel starts with no finger, so its deadline starts at once.
        let started = CACurrentMediaTime()
        #expect(control.accessibilityRefresh())
        await until { gate.started == 1 }
        #expect(home.pulling, "the wheel turns, and Home did not hear it")
        #expect(home.toast(linkDown: linkDown) == (linkDown ? .unreachable : nil),
                "while the wheel turns, a pull's retry adds no toast (#74996)")

        await until { !control.isRefreshing }
        let ended = CACurrentMediaTime() - started
        #expect(!control.isRefreshing, "the wheel kept turning on a read that never answered")
        #expect(ended >= longest - 0.05 && ended < longest + 1, "the wheel ended \(ended) s in")
        #expect(home.retries == 1, "the read is still out")
        #expect(!home.pulling, "the wheel has gone at its deadline, and Home still counts the pull")
        #expect(home.toast(linkDown: linkDown) == .reconnecting,
                "after the wheel, the toast is not what a retry with no pull shows")

        // The read answers: the toast says what it said before the pull.
        gate.finish()
        await until { home.retries == 0 }
        #expect(home.toast(linkDown: linkDown) == (linkDown ? .unreachable : nil))
        #expect(!home.pulling)
    }

    /// A read that answers before the deadline: the wheel ends with the read, and no toast comes between
    /// (the retry is over by the time the wheel says it ended).
    @Test func aReadThatAnswersInTimeShowsNoToastAfterTheWheel() async throws {
        let gate = Gate()
        let home = Home()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let list = UIScrollView(frame: root.view.bounds)
        list.contentInsetAdjustmentBehavior = .never
        list.contentSize = CGSize(width: 402, height: 4000)
        root.view.addSubview(list)
        let control = ListPullToRefresh(scrollView: list, pacer: RefreshPacer(minimum: .zero), armed: nil,
                                        hold: .milliseconds(100), longest: .milliseconds(1500)) {
            home.retries += 1
            await home.run.run { await gate.run() }
            home.retries -= 1
        }
        control.onRefreshingChanged = { showing in
            home.pulling = showing
            if !showing { home.atTheWheelsEnd.append(home.toast(linkDown: false)) }
        }
        defer { control.detach() }
        #expect(control.accessibilityRefresh())
        await until { gate.started == 1 }
        gate.finish()
        await until { !control.isRefreshing }
        #expect(!control.isRefreshing)
        #expect(home.atTheWheelsEnd == [nil], "the toast as a read that answered in time ended the wheel: \(home.atTheWheelsEnd)")
    }
}
#endif
