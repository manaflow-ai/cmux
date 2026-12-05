import CmuxMobileModel
import Foundation
import Testing

/// Starting cmux on an offline Mac from the phone (PROTOCOL.md "Starting cmux from a phone"): Start cmux
/// shows only for a Mac whose standby helper is connected, "Starting…" holds until the Mac comes online,
/// and a start that does not bring cmux up says why with Try Again. These fail if the offline empty state
/// offers a start the Mac cannot take, or says "Starting" forever.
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
        #expect(copy?.action == "Try Again")
    }

    @Test func aRefusalOrAGoneHelperEndsItAtOnce() {
        var starts = MacStarts()
        starts.listed("m", standby: true, online: false)
        var start = starts.begin("m")
        starts.answered("m", start: start, failure: .refused("not_paired"))
        #expect(starts.phase("m") == .failed(.refused("not_paired")))
        #expect(MacStartCopy(macName: "Studio", phase: starts.phase("m"))?.message
            == "Studio doesn't allow this phone to start cmux. Open cmux on the Mac and pair again.")
        // Try Again: a new start; an answer for the old one changes nothing.
        let old = start
        start = starts.begin("m")
        starts.answered("m", start: old, failure: .unreachable)
        #expect(starts.phase("m") == .starting)
        starts.answered("m", start: start, failure: .unavailable)
        #expect(starts.phase("m") == .failed(.unavailable))
        #expect(MacStartCopy(macName: "Studio", phase: starts.phase("m"))?.message == "Studio can't be reached. It may be asleep or off.")
        starts.forget("m")
        #expect(starts.phase("m") == .unavailable)
    }
}
