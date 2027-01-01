import Foundation
import Testing
@testable import CmuxMobileRealtime

/// The phone's call system: it carries each request straight back, as CallKit does, and records reports.
@MainActor
final class FakeCallSystem: SystemCallProvider {
    var perform: (@MainActor (SystemCallAction) -> Bool)?
    var audioChanged: (@MainActor (Bool) -> Void)?
    var didReset: (@MainActor () -> Void)?
    var othersEnded: (@MainActor () -> Void)?
    var refuses = false
    var log: [String] = []

    struct Refused: Error {}

    private func ask(_ action: SystemCallAction) throws {
        guard !refuses, perform?(action) == true else { throw Refused() }
    }

    func requestStart(_ id: UUID, name: String) async throws { log.append("start \(name)"); try ask(.start(id)) }
    func requestEnd(_ id: UUID) async throws { log.append("end"); try ask(.end(id)) }
    func requestMute(_ id: UUID, _ muted: Bool) async throws { try ask(.mute(id, muted)) }
    func requestHold(_ id: UUID, _ held: Bool) async throws { try ask(.hold(id, held)) }
    func ring(_ id: UUID, name: String) async throws {
        if refuses { throw Refused() }
        log.append("ring \(name)")
    }
    func reportConnecting(_ id: UUID) { log.append("connecting") }
    func reportConnected(_ id: UUID) { log.append("connected") }
    func reportEnded(_ id: UUID, _ reason: SystemCallEnd) { log.append("ended \(reason)") }
}

@MainActor
@Suite struct SystemCallTests {
    let system = FakeCallSystem()

    func phone(begins: Bool = true, ringTimeout: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(600)) }) -> SystemCallCoordinator {
        let phone = SystemCallCoordinator(provider: system, ringTimeout: ringTimeout)
        phone.onBegin = { _ in begins }
        return phone
    }

    @Test func anOutgoingCallIsPlacedConnectedAndEndedByChief() async {
        let phone = phone()
        #expect(await phone.place(name: "Chief"))
        #expect(phone.call?.stage == .connecting)
        phone.connected()
        #expect(phone.call?.stage == .active)
        phone.ended(failed: false)
        #expect(phone.call == nil)
        #expect(system.log == ["start Chief", "connecting", "connected", "ended remoteEnded"])
    }

    /// The other call's caller hung up: the system may leave this one held, so the app asks.
    @Test func aHeldCallComesBackWhenTheOtherCallEnds() async throws {
        let phone = phone()
        #expect(await phone.place(name: "Chief"))
        let id = try #require(phone.call?.id)
        #expect(system.perform?(.hold(id, true)) == true)
        #expect(phone.call?.isHeld == true)
        system.othersEnded?()
        await settle()
        #expect(phone.call?.isHeld == false)
    }

    @Test func aCallTheSystemKeepsHeldStaysHeld() async throws {
        let phone = phone()
        #expect(await phone.place(name: "Chief"))
        let id = try #require(phone.call?.id)
        _ = system.perform?(.hold(id, true))
        system.refuses = true
        await phone.resume()
        #expect(phone.call?.isHeld == true)
    }

    @Test func anAnsweredWaitStopsOnlyItsOwnRing() async {
        let phone = phone()
        let ring = UUID()
        #expect(await phone.ring(name: "Chief", id: ring))
        phone.stopRinging(.answeredElsewhere, id: UUID())
        #expect(phone.call?.id == ring)
        phone.stopRinging(.answeredElsewhere, id: ring)
        #expect(phone.call == nil)
    }

    @Test func aRefusedCallLeavesNothingBehind() async {
        system.refuses = true
        let phone = phone()
        #expect(await !phone.place(name: "Chief"))
        #expect(await !phone.ring(name: "Chief"))
        #expect(phone.call == nil)
    }

    @Test func answeringOnTheLockScreenBeginsTheCallOnce() async throws {
        let phone = phone()
        var began: [SystemCallCoordinator.Direction] = []
        phone.onBegin = { began.append($0.direction); return true }
        #expect(await phone.ring(name: "Chief"))
        #expect(await !phone.ring(name: "Chief"), "one call at a time")
        let id = try #require(phone.call?.id)
        #expect(system.perform?(.answer(id)) == true)
        #expect(system.perform?(.answer(id)) == false)
        #expect(began == [.incoming])
        phone.connected()
        #expect(system.log == ["ring Chief"], "an answered call is already connected for the system")
    }

    @Test func decliningEndsItWithoutBeginning() async throws {
        let phone = phone()
        var ended = 0
        phone.onEnd = { _ in ended += 1 }
        _ = await phone.ring(name: "Chief")
        #expect(system.perform?(.end(try #require(phone.call?.id))) == true)
        phone.ended(failed: false)
        #expect(ended == 1)
        #expect(phone.call == nil)
        #expect(system.log == ["ring Chief"], "nothing is reported for the person's own hang-up")
    }

    @Test(.timeLimit(.minutes(1))) func anUnansweredCallStopsRinging() async {
        let phone = phone(ringTimeout: {})
        _ = await phone.ring(name: "Chief")
        while phone.call != nil { await Task.yield() }
        #expect(system.log == ["ring Chief", "ended unanswered"])
    }

    @Test func dealtWithOnTheMacStopsRingingButNeverAnAnsweredCall() async throws {
        let phone = phone()
        _ = await phone.ring(name: "Chief")
        phone.stopRinging(.answeredElsewhere)
        #expect(phone.call == nil)
        _ = await phone.ring(name: "Chief")
        _ = system.perform?(.answer(try #require(phone.call?.id)))
        phone.stopRinging(.answeredElsewhere)
        #expect(phone.call != nil)
        #expect(system.log == ["ring Chief", "ended answeredElsewhere", "ring Chief"])
    }

    @Test func aCallThatCannotBeginFails() async {
        let phone = phone(begins: false)
        #expect(await !phone.place(name: "Chief"))
        #expect(phone.call == nil)
        #expect(system.log.last == "ended failed")
    }

    @Test func muteAndHoldFollowTheSystem() async throws {
        let phone = phone()
        var seen: [String] = []
        phone.onMute = { seen.append("mute \($0)") }
        phone.onHold = { seen.append("hold \($0)") }
        _ = await phone.place(name: "Chief")
        let id = try #require(phone.call?.id)
        await phone.setMuted(true)
        _ = system.perform?(.hold(id, true))
        #expect(phone.call?.isMuted == true)
        #expect(phone.call?.isHeld == true)
        _ = system.perform?(.hold(id, false))
        #expect(system.perform?(.mute(UUID(), true)) == false, "another call's action")
        #expect(seen == ["mute true", "hold true", "hold false"])
    }

    @Test func aPersonCanAlwaysMuteAndHangUp() async {
        let phone = phone()
        var muted = false
        var ended = false
        phone.onMute = { muted = $0 }
        phone.onEnd = { _ in ended = true }
        _ = await phone.place(name: "Chief")
        system.refuses = true
        await phone.setMuted(true)
        await phone.hangUp()
        #expect(muted)
        #expect(ended)
        #expect(phone.call == nil)
    }

    @Test func aResetEndsTheCall() async {
        let phone = phone()
        var ended = false
        phone.onEnd = { _ in ended = true }
        _ = await phone.place(name: "Chief")
        system.didReset?()
        #expect(ended)
        #expect(phone.call == nil)
    }

    @Test func theSpeakerNeverTakesTheSoundFromAirPods() {
        #expect(SystemCallSpeaker(startedInApp: true).usesSpeaker(hasHeadset: false))
        #expect(!SystemCallSpeaker(startedInApp: true).usesSpeaker(hasHeadset: true))
        #expect(!SystemCallSpeaker(startedInApp: false).usesSpeaker(hasHeadset: false), "answered at the ear")
        #expect(SystemCallSpeaker(chosen: true, startedInApp: false).usesSpeaker(hasHeadset: true), "the person's own tap wins")
    }

    @Test func aChoiceOfSpeakerOutlivesAHold() {
        var speaker = SystemCallSpeaker(startedInApp: true)
        let atStart = speaker.apply(hasHeadset: false)
        speaker.overridden(isOnSpeaker: true) // the app's own change coming back
        #expect(atStart && speaker.chosen == nil)
        speaker.chosen = false
        _ = speaker.apply(hasHeadset: false)
        speaker.overridden(isOnSpeaker: false)
        #expect(!speaker.usesSpeaker(hasHeadset: false), "back from hold, still at the ear")
        speaker.overridden(isOnSpeaker: true) // the system's Audio button
        #expect(speaker.usesSpeaker(hasHeadset: false))
    }
}

@Suite struct ChiefRingTests {
    let start = Date(timeIntervalSince1970: 1_000)
    func ask(_ id: String) -> ChiefRingAsk { ChiefRingAsk(id: id, kind: .question, agent: "Claude", workspace: "api") }

    @Test func aNewWaitRingsOnceAndOldOnesNever() {
        var rules = ChiefRingRules()
        #expect(rules.next(waiting: [ask("a")], isEnabled: true, appIsActive: false, isOnCall: false, now: start) == nil)
        #expect(rules.next(waiting: [ask("a"), ask("b")], isEnabled: true, appIsActive: false, isOnCall: false, now: start)?.id == "b")
        let later = start.addingTimeInterval(ChiefRingRules.cooldown + 1)
        #expect(rules.next(waiting: [ask("a"), ask("b")], isEnabled: true, appIsActive: false, isOnCall: false, now: later) == nil)
        #expect(rules.next(waiting: [ask("c")], isEnabled: true, appIsActive: false, isOnCall: false, now: later)?.id == "c")
    }

    @Test(arguments: [(false, false, false), (true, true, false), (true, false, true)])
    func itStaysQuiet(enabled: Bool, active: Bool, onCall: Bool) {
        var rules = ChiefRingRules()
        _ = rules.next(waiting: [], isEnabled: enabled, appIsActive: active, isOnCall: onCall, now: start)
        #expect(rules.next(waiting: [ask("a")], isEnabled: enabled, appIsActive: active, isOnCall: onCall, now: start) == nil)
    }

    /// Macs load one at a time: what a late one was already waiting on is old, and never rings.
    @Test func aMacThatLoadsLateDoesNotRingForItsOldWaits() {
        var rules = ChiefRingRules()
        let old = ChiefRingAsk(id: "b", kind: .question, agent: "Claude", workspace: "web", mac: "B")
        let new = ChiefRingAsk(id: "c", kind: .question, agent: "Claude", workspace: "web", mac: "B")
        _ = rules.next(waiting: [], macs: ["A"], isEnabled: true, appIsActive: false, isOnCall: false, now: start)
        #expect(rules.next(waiting: [old], macs: ["A", "B"], isEnabled: true, appIsActive: false, isOnCall: false, now: start) == nil)
        #expect(rules.next(waiting: [old, new], macs: ["A", "B"], isEnabled: true, appIsActive: false, isOnCall: false, now: start)?.id == "c")
    }

    @Test func aSecondAgentWithinFiveMinutesDoesNotRing() {
        var rules = ChiefRingRules()
        _ = rules.next(waiting: [], isEnabled: true, appIsActive: false, isOnCall: false, now: start)
        #expect(rules.next(waiting: [ask("a")], isEnabled: true, appIsActive: false, isOnCall: false, now: start) != nil)
        #expect(rules.next(waiting: [ask("a"), ask("b")], isEnabled: true, appIsActive: false, isOnCall: false, now: start.addingTimeInterval(60)) == nil)
    }

    @Test func thePushIsReadOrRefused() {
        let push = ChiefRingPush(payload: ["aps": [String: Any](), "cmuxCall": ["v": 1, "kind": "permission", "eventId": "e", "mac": "m", "sessionId": "s"]])
        #expect(push?.kind == .permission)
        #expect(push?.sessionID == "s")
        #expect(ChiefRingPush(payload: ["cmuxCall": ["v": 2, "kind": "permission", "eventId": "e", "mac": "m"]]) == nil)
        #expect(ChiefRingPush(payload: [:]) == nil)
    }
}
