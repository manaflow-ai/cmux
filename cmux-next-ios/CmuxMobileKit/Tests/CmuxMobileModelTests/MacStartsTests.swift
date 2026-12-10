import CmuxMobileModel
import Foundation
import Testing

/// Starting cmux on an offline Mac from the phone (PROTOCOL.md "Starting cmux from a phone"): Start cmux
/// shows only for a Mac whose standby helper is connected, "Starting…" holds until the Mac comes online,
/// and a start that does not bring cmux up says why, offering Start cmux again only where asking again can help
/// (never a bare "Try Again", which check-retry-prompts.py refuses). These fail if the offline empty state offers a
/// start the Mac cannot take, a button that cannot help, or says "Starting" forever.
@Suite struct MacStartsTests {
    @Test func startShowsOnlyForAMacInStandby() {
        var starts = MacStarts()
        #expect(starts.phase("m") == .unavailable)
        #expect(MacStartCopy(macName: "Studio", phase: starts.phase("m")) == nil, "no button: the plain offline state")
        starts.listed("m", standby: true, online: false)
        #expect(starts.phase("m") == .available)
        let copy = MacStartCopy(macName: "Studio", phase: starts.phase("m"))
        #expect(copy?.title == "cmux isn't open on Studio")
        #expect(copy?.action == "Start cmux")
        // The helper went away (the setting turned off, or the Mac went to sleep).
        starts.listed("m", standby: false, online: false)
        #expect(starts.phase("m") == .unavailable)
    }

    @Test func startingHoldsUntilTheMacComesOnline() {
        var starts = MacStarts()
        starts.listed("m", standby: true, online: false)
        let start = starts.begin("m")
        #expect(starts.phase("m") == .starting)
        #expect(MacStartCopy(macName: "Studio", phase: .starting)?.title == "Starting cmux on Studio…")
        #expect(MacStartCopy(macName: "Studio", phase: .starting)?.action == nil)
        // The Mac said it is opening cmux: still starting.
        starts.answered("m", start: start, failure: nil)
        #expect(starts.phase("m") == .starting)
        // Presence: cmux came up (its helper's socket stays too). The start is done.
        starts.listed("m", standby: true, online: true)
        #expect(starts.phase("m") == .available, "done: an offline Mac later offers Start again")
        // A late patience timer for that start changes nothing.
        starts.timedOut("m", start: start)
        #expect(starts.phase("m") == .available)
    }

    @Test func aStartThatNeverComesUpSaysSo() {
        var starts = MacStarts()
        starts.listed("m", standby: true, online: false)
        let start = starts.begin("m")
        starts.answered("m", start: start, failure: nil)
        starts.timedOut("m", start: start)
        #expect(starts.phase("m") == .failed(.timedOut))
        let copy = MacStartCopy(macName: "Studio", phase: starts.phase("m"))
        #expect(copy?.title == "cmux didn't start on Studio")
        #expect(copy?.message == "It may still be starting. If it doesn't open, open cmux on the Mac.")
        #expect(copy?.action == "Start cmux", "a second start is the person's call")
    }

    @Test func aRefusalOrAGoneHelperEndsItAtOnce() {
        var starts = MacStarts()
        starts.listed("m", standby: true, online: false)
        var start = starts.begin("m")
        starts.answered("m", start: start, failure: .refused("not_paired"))
        #expect(starts.phase("m") == .failed(.refused("not_paired")))
        #expect(MacStartCopy(macName: "Studio", phase: starts.phase("m"))?.message
            == "Studio doesn't allow this phone to start cmux. Open cmux on the Mac and pair again.")
        #expect(MacStartCopy(macName: "Studio", phase: starts.phase("m"))?.action == nil, "asking again gets the same refusal")
        // A new start (from the kept rows' line); an answer for the old one changes nothing.
        let old = start
        start = starts.begin("m")
        #expect(starts.isCurrent("m", start: start))
        #expect(!starts.isCurrent("m", start: old))
        starts.answered("m", start: old, failure: .unreachable)
        #expect(starts.phase("m") == .starting)
        starts.answered("m", start: start, failure: .unavailable)
        #expect(starts.phase("m") == .failed(.unavailable))
        let gone = MacStartCopy(macName: "Studio", phase: starts.phase("m"))
        #expect(gone?.message == "Studio can't be reached. It may be asleep or off.")
        #expect(gone?.action == nil, "no helper: a start cannot reach it")
        // The helper connects again (the Mac woke): Start cmux shows again.
        starts.listed("m", standby: true, online: false)
        #expect(starts.phase("m") == .available)
        starts.forget("m")
        #expect(starts.phase("m") == .unavailable)
    }

    /// Only a failure where asking again can help offers Start cmux, and no failure's words ask to try again.
    @Test func everyFailureSaysWhatToDoWithoutATryAgain() {
        let cases: [(MacStarts.Failure, String, Bool)] = [
            (.refused("not_paired"), "Studio doesn't allow this phone to start cmux. Open cmux on the Mac and pair again.", false),
            (.refused("app_missing"), "cmux isn't installed where it was on Studio.", false),
            (.refused("launch_failed"), "Studio couldn't open cmux. Open it on the Mac.", false),
            (.refused("rate_limited"), "Studio was asked to start cmux too often. Wait a minute before you start it again.", true),
            (.refused("stale"), "Studio refused the request. Open cmux on the Mac.", false),
            (.unavailable, "Studio can't be reached. It may be asleep or off.", false),
            (.unreachable, "The request didn't get through. Check your connection.", true),
            (.timedOut, "It may still be starting. If it doesn't open, open cmux on the Mac.", true),
        ]
        for (failure, message, again) in cases {
            let copy = MacStartCopy(macName: "Studio", phase: .failed(failure))
            #expect(copy?.message == message)
            #expect(copy?.action == (again ? "Start cmux" : nil), "\(failure)")
            #expect(failure.canStartAgain == again)
            // Bound first: #expect left `!(copy?.message ?? "").localizedCaseInsensitiveContains(...)` unevaluated
            // and failed it for every case (ios-live run 20261205T113714Z-39226).
            let text = copy?.message ?? ""
            let tryAgain = text.range(of: "try again", options: .caseInsensitive)
            #expect(tryAgain == nil, "\(failure): \(text)")
        }
    }

    /// A request that got no answer is sent again on its own twice (about 1 s, then 3 s, jittered), then the
    /// start says it did not get through.
    @Test func aRequestWithNoAnswerRetriesTwiceThenStops() {
        #expect(MacStarts.retryDelay(after: 1, jitter: 1) == .seconds(1))
        #expect(MacStarts.retryDelay(after: 2, jitter: 1) == .seconds(3))
        #expect(MacStarts.retryDelay(after: 3, jitter: 1) == nil)
        #expect(MacStarts.retryDelay(after: 0, jitter: 1) == nil)
        #expect(MacStarts.retryDelay(after: 1, jitter: 0.5) == .milliseconds(500))
        #expect(MacStarts.retryDelay(after: 2, jitter: 9) == .milliseconds(4500), "jitter is clamped to 1.5")
    }
}
