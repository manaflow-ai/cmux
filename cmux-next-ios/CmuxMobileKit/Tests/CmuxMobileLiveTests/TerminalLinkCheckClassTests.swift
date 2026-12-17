import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileLive
@testable import CmuxMobileTransport

#if os(iOS)
/// What a terminal's link check (`TerminalLinkCheck`) is wired to, on a real coordinator.
///
/// The check exists to tell a stuck attach channel from a link whose data is slow. The link's own
/// ping cannot tell them apart: it is a control frame, and the link's writer sends control frames
/// before any channel's data. With an upload filling the link it came back in one round trip
/// while the attach channel's ping waited behind the upload, so the check said "stuck" and the
/// terminal reattached (bench, 2026-12-13: 5 reattaches during one slow upload, each 38 to 42 s).
extension MultiMacLinkTests {
    /// Whether the check of Mac `m1`'s terminal answers within a moment.
    private func checkAnswers(_ dialer: PerMacDialer) async -> Bool? {
        let key = "cmuxMobile.live.mac.t-multimac"
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let store = emptyStore()
        let live = coordinator(store: store, dialer: dialer)
        defer { live.stop() }
        live.showing(macIDs: nil)
        await settle { store.macDataPhase("m1") == .live }
        guard let check = live.terminalSession(tabID: "s1", programName: "zsh", macID: "m1")?.linkCheck else { return nil }
        let (answers, feed) = AsyncStream<Bool>.makeStream()
        let asking = Task {
            let answered = await check.pong()
            feed.yield(answered)
        }
        let window = Task {
            try? await Task.sleep(for: .milliseconds(300)) // test: a window for an answer that must not come
            feed.yield(false)
        }
        defer {
            asking.cancel()
            window.cancel()
        }
        for await answer in answers { return answer }
        return nil
    }

    /// The link's control frames get through, and no channel of the terminal's class answers a
    /// ping: the link's data is slow, so the check must not say the link answers.
    @Test func theCheckDoesNotAnswerWhileNoChannelOfTheTerminalsClassDoes() async {
        let dialer = PerMacDialer()
        dialer.daemonPingsUnanswered = true
        #expect(await checkAnswers(dialer) == false)
    }

    /// A second channel that answers its ping: the link carries the terminal's class of data.
    @Test func theCheckAnswersWhenASecondChannelDoes() async {
        #expect(await checkAnswers(PerMacDialer()) == true)
    }
}
#endif
