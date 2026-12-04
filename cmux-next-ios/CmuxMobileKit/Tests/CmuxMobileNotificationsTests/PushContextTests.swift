import Foundation
import Testing
import UserNotifications
@testable import CmuxMobileNotifications

/// I63: the banner and presentation a push with the Mac's sealed context gets, and that a
/// push without one keeps the banner it had (the Worker's `alert`, `PushTrustGate.matches`).
@Suite struct PushContextTests {
    static func payload(_ kind: PushKind, agent: String? = "Claude Code", workspace: String? = "api-server",
                        title: String? = nil, body: String? = nil, tail: [String] = [], state: PushPayload.State? = nil,
                        previews: Bool = true, context: PushContext?) -> PushPayload {
        PushPayload(mac: "mac-1", macName: "Mac mini", kind: kind, eventId: "e1", agent: agent, workspace: workspace,
                    tabId: "s7", notificationId: "n7", title: title, body: body, tail: tail, state: state,
                    previews: previews, context: context)
    }

    @Test func aCommandReadsWhoWhereWhatAndTheCommand() {
        let p = Self.payload(.permission, title: "Bash",
                             context: PushContext(action: "command", detail: "npm run migrate -- --env staging", tool: "Bash",
                                                  folder: "api-server", branch: "main"))
        let banner = PushBanner(payload: p)
        #expect(banner.title == "Claude Code · api-server")
        #expect(banner.subtitle == "Wants to run a command")
        #expect(banner.body == "npm run migrate -- --env staging")
    }

    @Test func aFinishedTurnWithItsMessage() {
        let p = Self.payload(.completed, state: .finished,
                             context: PushContext(action: "finished", detail: "Fixed the 2 failing auth tests."))
        #expect(PushBanner(payload: p) == PushBanner(title: "Claude Code · api-server", subtitle: "Finished",
                                                     body: "Fixed the 2 failing auth tests."))
    }

    @Test func aFinishedTurnWithoutAMessageIsTwoCalmLines() {
        let p = Self.payload(.completed, workspace: "cli-tools", state: .finished,
                             context: PushContext(action: "finished", folder: "cli-tools"))
        #expect(PushBanner(payload: p) == PushBanner(title: "Claude Code · cli-tools", body: "Finished"))
    }

    @Test func aQuestionShowsTheQuestion() {
        let q = PushQuestion(question: "Which docs version should the redirect point to?", header: nil, multiSelect: false,
                             allowsOther: false, options: [])
        var p = Self.payload(.question, context: PushContext(action: "question"))
        p.questions = [q]
        let banner = PushBanner(payload: p)
        #expect(banner.subtitle == "Has a question")
        #expect(banner.body == "Which docs version should the redirect point to?")
    }

    @Test func anErrorShowsTheError() {
        let p = Self.payload(.terminal, agent: "Codex", workspace: "web-app", title: "Codex reported an error", state: .failed,
                             context: PushContext(action: "error", detail: "error[E0425]: cannot find value `sealer`"))
        let banner = PushBanner(payload: p)
        #expect(banner.title == "Codex · web-app")
        #expect(banner.subtitle == "Stopped with an error")
        #expect(banner.body == "error[E0425]: cannot find value `sealer`")
    }

    /// No context, previews off, Chief, an unknown action or a context without an action: the
    /// banner the Worker writes, unchanged (the trust gate compares the two).
    @Test func withoutContextTheBannerIsUnchanged() {
        let plain = Self.payload(.completed, state: .finished, context: nil)
        #expect(PushBanner(payload: plain).title == "Claude Code finished")
        let off = Self.payload(.permission, title: "Bash", previews: false,
                               context: PushContext(action: "command", detail: "rm -rf build"))
        #expect(PushBanner(payload: off).title == "Claude Code needs permission")
        #expect(!PushBanner(payload: off).body.contains("rm -rf"))
        let where_ = Self.payload(.completed, state: .finished, context: PushContext(folder: "api-server"))
        #expect(PushBanner(payload: where_).title == "Claude Code finished")
        let chief = Self.payload(.chief, agent: "Chief", body: "The nightly is green.",
                                 context: PushContext(action: "finished", detail: "x"))
        #expect(PushBanner(payload: chief) == PushBanner(title: "Chief", body: "The nightly is green."))
    }

    @Test func anActionANewerMacAddsStillReadsByKind() {
        let p = Self.payload(.permission, context: PushContext(action: "teleport", detail: "somewhere"))
        let banner = PushBanner(payload: p)
        #expect(banner.subtitle == "Needs your permission")
        #expect(banner.body == "somewhere")
    }

    @Test func contextDecodesFromTheOpenedBoxAndSurvivesTheRoundTrip() throws {
        let json = #"{"v":2,"mac":"m","kind":"permission","agent":"Claude Code","workspace":"w","context":{"action":"edit","detail":"a.swift","tool":"","folder":"w","branch":7}}"#
        let p = try JSONDecoder().decode(PushPayload.self, from: Data(json.utf8))
        // An empty or mistyped field counts as missing, never the whole push.
        #expect(p.context == PushContext(action: "edit", detail: "a.swift", folder: "w"))
        #expect(PushPayload(userInfo: p.userInfo)?.context == p.context)
        // The trust gate's check: what the extension writes is what it reads back.
        let banner = PushBanner(payload: p)
        #expect(PushTrustGate.matches(.init(title: banner.title, subtitle: banner.subtitle ?? "", body: banner.body,
                                            category: p.category.rawValue), p))
    }

    @Test func asksInterruptAndRankFirst() {
        let ask = PushPresentation(payload: Self.payload(.permission, context: nil))
        #expect(ask.interruption == .timeSensitive)
        let error = PushPresentation(payload: Self.payload(.failed, state: .failed, context: nil))
        let done = PushPresentation(payload: Self.payload(.completed, state: .finished, context: nil))
        let program = PushPresentation(payload: Self.payload(.terminal, context: nil))
        #expect(error.interruption == .active && done.interruption == .active && program.interruption == .active)
        #expect(ask.relevance > error.relevance && error.relevance > done.relevance && done.relevance > program.relevance)
        // A terminal agent's error (kind terminal, state failed) ranks as an error.
        #expect(PushPresentation(payload: Self.payload(.terminal, state: .failed, context: nil)).relevance == error.relevance)
    }

    @Test func codeDetailsAreMonospacedAndMessagesAreNot() {
        #expect(PushContext(action: "command").detailIsCode)
        #expect(PushContext(action: "edit").detailIsCode)
        #expect(!PushContext(action: "finished").detailIsCode)
        #expect(!PushContext(action: "question").detailIsCode)
    }
}
