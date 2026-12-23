import Foundation
import Testing
@testable import CmuxNextPhone

/// iPhone Use's setup checklist (owner 2026-12-14: the one line alone left people unsure what comes after it): every
/// step in order, the ones before the current step done, AssistiveTouch a check for the person once the rest is done.
@Suite struct IPhoneBluetoothStepsTests {
    typealias Step = IPhoneBluetoothStatus.Step

    static func states(_ next: IPhoneBluetoothStatus.Next?) -> [Step: IPhoneBluetoothStatus.StepState] {
        let status = IPhoneBluetoothStatus(phone: nil, phoneName: "iPhone", next: next, macName: "Aziz’s MacBook Pro")
        return Dictionary(uniqueKeysWithValues: status.steps.map { ($0.step, $0.state) })
    }

    @Test func everyStepShowsInThePersonsOrder() {
        let status = IPhoneBluetoothStatus(phone: nil, phoneName: nil, next: .pair, macName: "Mac")
        #expect(status.steps.map(\.step) == [.trust, .macBluetooth, .allowBluetooth, .pair, .developerMode, .assistiveTouch])
        #expect(status.steps.allSatisfy { !$0.title.isEmpty && !$0.detail.isEmpty })
    }

    @Test(arguments: [
        (IPhoneBluetoothStatus.Next.trust, Step.trust), (.connectPhone, .trust), (.macBluetoothOff, .macBluetooth),
        (.allowBluetooth, .allowBluetooth), (.pair, .pair), (.developerMode, .developerMode),
    ])
    func theNextStepIsCurrentAndTheOnesBeforeItAreDone(next: IPhoneBluetoothStatus.Next, current: Step) {
        let states = Self.states(next)
        let order = Step.allCases
        let index = order.firstIndex(of: current)!
        #expect(states[current] == .current)
        #expect(order[..<index].allSatisfy { states[$0] == .done })
        #expect(order[(index + 1)...].allSatisfy { states[$0] == .todo })
    }

    @Test func readyLeavesOnlyAssistiveTouchForThePersonToCheck() {
        let states = Self.states(nil)
        #expect(Step.allCases.dropLast().allSatisfy { states[$0] == .done })
        #expect(states[.assistiveTouch] == .unknown)
    }

    @Test func aBluetoothProblemMarksNoStepCurrent() {
        // The helper refused (outdated, unavailable): Trust and Bluetooth are done, the line says what's wrong.
        let states = Self.states(.unavailable("Update cmux to use iPhone Use: the cmux Helper is too old."))
        #expect(states[.trust] == .done && states[.macBluetooth] == .done)
        #expect(!states.values.contains(.current))
    }

    @Test func whileCheckingNothingIsDone() {
        let states = Self.states(.checking)
        #expect(!states.values.contains(.done) && !states.values.contains(.current))
    }

    @Test func theTrustStepSaysToKeepTheCablePluggedIn() {
        // A user's agent had to explain that the cable stays in (2026-12-18): the screen and readiness go over it,
        // Bluetooth carries only the input. The first step says so.
        let status = IPhoneBluetoothStatus(phone: nil, phoneName: nil, next: .trust, macName: "Mac")
        let detail = status.steps.first { $0.step == .trust }?.detail ?? ""
        #expect(detail.contains("Keep it plugged in"))
        #expect(detail.contains("screen over the cable"))
    }

    @Test func thePairStepNamesThisMac() {
        let status = IPhoneBluetoothStatus(phone: nil, phoneName: nil, next: .pair, macName: "Aziz’s MacBook Pro")
        #expect(status.steps.first { $0.step == .pair }?.detail.contains("Aziz’s MacBook Pro") == true)
    }
}

/// The phone tab's picker (owner 2026-12-14): real iPhones and simulators in their own groups, each phone by model
/// when its name doesn't say it.
@Suite struct PhonePickerSectionTests {
    static func device(_ mode: PhoneMode, _ raw: String, name: String, model: String, os: String = "iOS 27.2") -> PhoneDevice {
        PhoneDevice(id: PhoneDeviceID(mode: mode, raw: raw), name: name, model: model, osVersion: os, state: .ready)
    }

    @Test func aPhoneStillCalledIPhoneShowsItsModel() {
        #expect(Self.device(.device, "A", name: "iPhone", model: "iPhone 16 Plus").pickerTitle == "iPhone 16 Plus · iOS 27.2")
        #expect(Self.device(.device, "B", name: "Aziz", model: "iPhone 17 Pro Max", os: "iOS 26.4.2").pickerTitle
            == "Aziz · iPhone 17 Pro Max · iOS 26.4.2")
        #expect(Self.device(.simulator, "C", name: "iPhone 17 Pro", model: "iPhone 17 Pro").pickerTitle == "iPhone 17 Pro · iOS 27.2")
        #expect(Self.device(.simulator, "D", name: "simulator-panes (light)", model: "iPhone 16e").pickerTitle
            == "simulator-panes (light) · iPhone 16e · iOS 27.2")
    }

    @Test func realPhonesAndSimulatorsAreGroupedRealFirst() {
        let sim = Self.device(.simulator, "S", name: "iPhone 17", model: "iPhone 17")
        let real = Self.device(.device, "R", name: "iPhone", model: "iPhone 16 Plus")
        let sections = PhonePickerSection.sections([sim, real])
        #expect(sections.map(\.header) == [PhoneStrings.realPhones, PhoneStrings.simulators])
        #expect(sections.map { $0.devices.map(\.id) } == [[real.id], [sim.id]])
    }

    @Test func oneKindOfPhoneGetsNoHeader() {
        let sims = [Self.device(.simulator, "S1", name: "iPhone 17", model: "iPhone 17"),
                    Self.device(.simulator, "S2", name: "iPhone 16e", model: "iPhone 16e")]
        #expect(PhonePickerSection.sections(sims) == [PhonePickerSection(header: nil, devices: sims)])
    }
}
