import CmuxNextCompat
import CoreGraphics
import Foundation
import Testing
@testable import CmuxNextPhone

/// iPhone Use's inputs on a simulator: double tap, long press, drag with a hold, and named keys with modifiers.
@Suite struct IPhoneUseInputTests {
    let sim = PhoneDeviceID(mode: .simulator, raw: "SIM-1")

    private func touches(_ input: PhoneInput) async throws -> [PhoneTouch] {
        let hid = FakeSimulatorHID()
        try await XcodePhoneBackend(runner: FakePhoneRunner(), hid: hid).send(input, to: sim)
        guard case .touches(let touches) = try #require(hid.sent.first) else { Issue.record("no touches"); return [] }
        return touches
    }

    @Test func aDoubleTapIsTwoTapsAtThePointInsideTheDoubleTapInterval() async throws {
        let touches = try await touches(.doubleTap(PhonePoint(x: 100, y: 200)))
        #expect(touches.map(\.phase) == [.began, .ended, .began, .ended])
        #expect(touches.allSatisfy { $0.x == 0.25 && $0.y == 0.25 })
        #expect(zip(touches, touches.dropFirst()).allSatisfy { $0.offset < $1.offset })
        #expect(touches[3].offset <= .milliseconds(400), "inside iOS's double-tap interval")
    }

    @Test func aLongPressHoldsForItsSeconds() async throws {
        let touches = try await touches(.longPress(PhonePoint(x: 200, y: 400), seconds: 1.5))
        #expect(touches.first?.phase == .began)
        #expect(touches.last == PhoneTouch(phase: .ended, x: 0.5, y: 0.5, offset: .milliseconds(1500)))
        #expect(touches.allSatisfy { $0.x == 0.5 && $0.y == 0.5 }, "a long press never moves")
    }

    @Test func aDragHoldsStillBeforeItMoves() async throws {
        let touches = try await touches(.drag(from: PhonePoint(x: 100, y: 100), to: PhonePoint(x: 300, y: 700), seconds: 0.3, hold: 0.8))
        #expect(touches.first == PhoneTouch(phase: .began, x: 0.25, y: 0.125, offset: .zero))
        // Nothing moves away from the start before the hold ends.
        let moving = touches.filter { $0.x != 0.25 || $0.y != 0.125 }
        #expect(moving.allSatisfy { $0.offset >= .milliseconds(800) })
        #expect(touches.last?.phase == .ended)
        #expect(touches.last?.x == 0.75 && touches.last?.y == 0.875)
        #expect(touches.last!.offset >= .milliseconds(1100))
    }

    @Test func aDragOffTheScreenIsRefused() async {
        let backend = XcodePhoneBackend(runner: FakePhoneRunner(), hid: FakeSimulatorHID())
        await #expect(throws: PhoneError.outsideScreen) {
            try await backend.send(.drag(from: PhonePoint(x: 10, y: 10), to: PhonePoint(x: 900, y: 10), seconds: 0.2, hold: 0), to: sim)
        }
    }

    @Test func aKeyIsPressedWithItsModifiersAndRepeated() async throws {
        let hid = FakeSimulatorHID()
        try await XcodePhoneBackend(runner: FakePhoneRunner(), hid: hid)
            .send(.key(.left, modifiers: [.shift, .command], repeat: 3), to: sim)
        let stroke = PhoneKeyStroke(usage: 0x50, shift: true, command: true)
        #expect(hid.sent == [.keys([stroke, stroke, stroke])])
    }

    @Test func returnDeleteAndEscapeAreTheirHIDUsages() async throws {
        let hid = FakeSimulatorHID()
        let backend = XcodePhoneBackend(runner: FakePhoneRunner(), hid: hid)
        for key in [PhoneKey.return, .delete, .escape] { try await backend.send(.key(key, modifiers: [], repeat: 1), to: sim) }
        #expect(hid.sent == [.keys([PhoneKeyStroke(usage: 0x28)]), .keys([PhoneKeyStroke(usage: 0x2A)]), .keys([PhoneKeyStroke(usage: 0x29)])])
    }

    @Test func modifiersArePressedInOrderAndReleasedInReverse() {
        let stroke = PhoneKeyStroke(.tab, modifiers: [.shift, .control, .option, .command])
        #expect(stroke.modifierUsages == [0xE3, 0xE0, 0xE2, 0xE1])
    }

    @Test func modifierNamesReadTheShortForms() {
        #expect(PhoneKeyModifiers(names: ["cmd", "ctrl", "alt", "shift"]) == [.command, .control, .option, .shift])
        #expect(PhoneKeyModifiers(names: ["hyper"]) == nil)
        #expect(PhoneKeyModifiers(names: [])?.isEmpty == true)
    }

    @Test func newInputsAreAllowedWhereTheirOlderKindIs() throws {
        let touch = PhoneCapabilities.touch.union(.keyboard)
        for input in [PhoneInput.doubleTap(PhonePoint(x: 1, y: 1)), .longPress(PhonePoint(x: 1, y: 1), seconds: 1),
                      .drag(from: PhonePoint(x: 1, y: 1), to: PhonePoint(x: 2, y: 2), seconds: 0.2, hold: 0),
                      .key(.return, modifiers: [], repeat: 1)] {
            #expect(input.check(on: sim, touch).allowed, "\(input)")
            #expect(!input.check(on: sim, []).allowed, "\(input)")
        }
        #expect(PhoneInput.doubleTap(PhonePoint(x: 1, y: 1)).kind == "double-tap" || PhoneInput.doubleTap(PhonePoint(x: 1, y: 1)).kind == "double_tap")
    }
}
