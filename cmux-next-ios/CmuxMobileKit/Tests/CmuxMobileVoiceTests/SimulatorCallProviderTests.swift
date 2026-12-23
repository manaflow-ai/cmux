#if os(iOS) && DEBUG && targetEnvironment(simulator)
import CmuxMobileRealtime
import Testing
@testable import CmuxMobileVoice

/// The Simulator's stand-in for the call system: every in-app state of a Chief call can be reached.
@MainActor
struct SimulatorCallProviderTests {
    private func phone() -> (SystemCallCoordinator, SimulatorCallProvider) {
        let provider = SimulatorCallProvider()
        let phone = SystemCallCoordinator(provider: provider, ringTimeout: { try await Task.sleep(for: .seconds(3600)) })
        phone.onBegin = { _ in true }
        return (phone, provider)
    }

    @Test func aPlacedCallStaysUpUntilHungUp() async {
        let (phone, _) = phone()
        #expect(await phone.place(name: "Chief"))
        phone.connected()
        #expect(phone.call?.stage == .active)
        await phone.hangUp()
        #expect(phone.call == nil)
    }

    @Test func aRingIsAnsweredThenHeldAndResumed() async {
        let (phone, provider) = phone()
        #expect(await phone.ring(name: "Chief"))
        #expect(provider.isRinging)
        provider.answer()
        #expect(phone.call?.stage == .connecting)
        provider.hold(true)
        #expect(phone.call?.isHeld == true)
        provider.hold(false)
        #expect(phone.call?.isHeld == false)
    }

    @Test func aStoppedRingCannotBeAnswered() async {
        let (phone, provider) = phone()
        #expect(await phone.ring(name: "Chief"))
        phone.stopRinging(.answeredElsewhere)
        provider.answer()
        #expect(phone.call == nil)
    }
}
#endif
