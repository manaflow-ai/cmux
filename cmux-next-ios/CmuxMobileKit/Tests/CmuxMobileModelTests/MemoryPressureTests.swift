import CmuxMobileModel
import Testing

/// A memory warning runs the handlers of owners still alive, and forgets the rest.
@Suite struct MemoryPressureTests {
    @MainActor @Test func memoryPressureRunsLiveHandlersOnly() {
        let pressure = MemoryPressure(observesSystem: false)
        final class Owner { var calls = 0 }
        var owner: Owner? = Owner()
        let counter = Owner()
        pressure.register(owner!) { counter.calls += 1 }
        pressure.relieve()
        #expect(counter.calls == 1)
        owner = nil
        pressure.relieve()
        #expect(counter.calls == 1)
        #expect(pressure.registeredCount == 0)
    }
}
