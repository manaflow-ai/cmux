import CmuxNextDesignTokens
import Foundation
import Observation
import Testing

/// Variant switches (VariantSwitch.swift): a registry of competing implementations the person flips in
/// one DEV build, stored as choice tunables under `variants.<name>`.
@MainActor @Suite(.serialized) struct VariantSwitchTests {
    private static let inset = VariantSwitch("test.splitInset", default: "a", ("a", "Inset"), ("b", "Flush"),
                                             help: "For this test only.")

    private func activeStore(_ switches: [VariantSwitch] = [inset]) -> TunableStore {
        let store = TunableStore()
        store.register(switches.map(\.descriptor))
        store.activate(file: nil)
        return store
    }

    /// The shipped registry is valid: every lane's switch has a unique dotted name, two or more
    /// variants and a default among them.
    @Test func theShippedRegistryIsValid() {
        #expect(VariantSwitch.problems(in: VariantSwitch.all) == [])
        #expect(VariantSwitch.all.allSatisfy { $0.descriptor.section == .variants })
    }

    /// A switch is a choice tunable in the Variants section, keyed `variants.<name>`.
    @Test func aSwitchIsAChoiceTunableInTheVariantsSection() {
        let descriptor = Self.inset.descriptor
        #expect(descriptor.key == "variants.test.splitInset")
        #expect(descriptor.section == .variants)
        #expect(descriptor.readCadence == .live)
        #expect(descriptor.kind == .choice([TunableChoiceOption(value: "a", title: "Inset"),
                                            TunableChoiceOption(value: "b", title: "Flush")]))
        #expect(descriptor.defaultValue == .choice("a"))
    }

    /// A set changes the next read; a reset goes back to the default; a variant the switch does not
    /// have is refused and the read keeps what it had.
    @Test func setAndResetChangeTheNextRead() {
        let store = activeStore()
        #expect(Self.inset.current(in: store) == "a")
        #expect(store.set(Self.inset.key, .choice("b")) == .choice("b"))
        #expect(Self.inset.current(in: store) == "b")
        #expect(store.set(Self.inset.key, .choice("c")) == nil)
        #expect(Self.inset.current(in: store) == "b")
        store.reset([Self.inset.key])
        #expect(Self.inset.current(in: store) == "a")
    }

    /// A read in an Observation-tracked scope is told when its switch changes: the live path a view
    /// takes, with no relaunch.
    @Test func aTrackedReadIsToldOfAChange() {
        let store = activeStore()
        let told = Told()
        withObservationTracking { _ = Self.inset.current(in: store) } onChange: { told.mark() }
        store.set(Self.inset.key, .choice("b"))
        #expect(told.happened)
    }

    /// Release and RC never activate the store: every switch runs its default, whatever was stored.
    @Test func anInactiveStoreRunsTheDefault() {
        let store = TunableStore()
        store.register([Self.inset.descriptor])
        #expect(store.set(Self.inset.key, .choice("b")) == .choice("b"))
        #expect(Self.inset.current(in: store) == "a")
        #expect(Self.inset.settledCurrent(in: store) == "a")
    }

    /// The registry check names each kind of mistake a lane can make.
    @Test func theRegistryCheckNamesEachMistake() {
        let problems = VariantSwitch.problems(in: [
            Self.inset, Self.inset,
            VariantSwitch("Bad Name", default: "a", ("a", "A"), ("b", "B"), help: ""),
            VariantSwitch("one.variant", default: "a", ("a", "A"), help: ""),
            VariantSwitch("twice.listed", default: "a", ("a", "A"), ("a", "A again"), help: ""),
            VariantSwitch("spaced.value", default: "a", ("a", "A"), ("b c", "B"), help: ""),
            VariantSwitch("lost.default", default: "z", ("a", "A"), ("b", "B"), help: ""),
        ])
        #expect(problems == [
            "test.splitInset is declared twice",
            "Bad Name is not a dotted lowerCamel name such as motion.splitInset",
            "one.variant has fewer than two variants",
            "twice.listed lists a variant twice",
            "spaced.value has an empty variant or one with a space",
            "lost.default's default z is not one of its variants",
        ])
    }
}

/// Whether an Observation `onChange` ran (it may run off the test's actor).
private nonisolated final class Told: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func mark() { lock.withLock { value = true } }
    var happened: Bool { lock.withLock { value } }
}
