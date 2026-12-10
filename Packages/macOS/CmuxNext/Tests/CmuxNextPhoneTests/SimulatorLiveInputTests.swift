import AppKit
import CmuxNextCompat
import CoreGraphics
import Foundation
import Testing
@testable import CmuxNextPhone

/// Records what the iOS backend sends to the simulator's HID service.
final class FakeSimulatorHID: SimulatorHIDSending {
    enum Sent: Equatable {
        case touches([PhoneTouch])
        case keys([PhoneKeyStroke])
        case button(page: UInt32, usage: UInt32)
        case softwareKeyboard
    }

    private let state = Mutex<[Sent]>([])
    let size: CGSize
    init(screenPoints: CGSize = CGSize(width: 400, height: 800)) { size = screenPoints }
    var sent: [Sent] { state.withLock { $0 } }

    func screenSize(of udid: String) async throws -> CGSize { size }
    func send(touches: [PhoneTouch], to udid: String) async throws { state.withLock { $0.append(.touches(touches)) } }
    func send(keys: [PhoneKeyStroke], to udid: String) async throws { state.withLock { $0.append(.keys(keys)) } }
    func press(page: UInt32, usage: UInt32, on udid: String) async throws {
        state.withLock { $0.append(.button(page: page, usage: usage)) }
    }
    func toggleSoftwareKeyboard(on udid: String) async throws { state.withLock { $0.append(.softwareKeyboard) } }
}

@Suite struct SimulatorLiveInputTests {
    let sim = PhoneDeviceID(mode: .simulator, raw: "SIM-1")

    @Test func aTapIsADownAndUpAtTheNormalizedPoint() async throws {
        let hid = FakeSimulatorHID()
        try await XcodePhoneBackend(runner: FakePhoneRunner(), hid: hid).send(.tap(PhonePoint(x: 100, y: 200)), to: sim)
        #expect(hid.sent == [.touches([
            PhoneTouch(phase: .began, x: 0.25, y: 0.25, offset: .zero),
            PhoneTouch(phase: .ended, x: 0.25, y: 0.25, offset: .milliseconds(50)),
        ])])
    }

    @Test func aSwipeMovesInEvenStepsOverItsDuration() async throws {
        let hid = FakeSimulatorHID()
        try await XcodePhoneBackend(runner: FakePhoneRunner(), hid: hid)
            .send(.swipe(from: PhonePoint(x: 200, y: 700), to: PhonePoint(x: 200, y: 100), seconds: 0.2), to: sim)
        guard case .touches(let touches) = try #require(hid.sent.first) else { Issue.record("no touches"); return }
        #expect(touches.first?.phase == .began)
        #expect(touches.last == PhoneTouch(phase: .ended, x: 0.5, y: 0.125, offset: .milliseconds(200)))
        #expect(touches.dropFirst().dropLast().allSatisfy { $0.phase == .moved })
        // Offsets only grow, one step per 16 ms frame at most.
        #expect(zip(touches, touches.dropFirst()).allSatisfy { $0.offset < $1.offset })
        #expect(touches.count >= 12)
    }

    @Test func pointsOutsideTheScreenAreRefused() async {
        let backend = XcodePhoneBackend(runner: FakePhoneRunner(), hid: FakeSimulatorHID())
        await #expect(throws: PhoneError.outsideScreen) {
            try await backend.send(.tap(PhonePoint(x: 500, y: 10)), to: sim)
        }
    }

    @Test func typedASCIIBecomesHIDKeyStrokesWithShift() async throws {
        let hid = FakeSimulatorHID()
        try await XcodePhoneBackend(runner: FakePhoneRunner(), hid: hid).send(.text("aB1!\n"), to: sim)
        #expect(hid.sent == [.keys([
            PhoneKeyStroke(usage: 0x04, shift: false),
            PhoneKeyStroke(usage: 0x05, shift: true),
            PhoneKeyStroke(usage: 0x1E, shift: false),
            PhoneKeyStroke(usage: 0x1E, shift: true),
            PhoneKeyStroke(usage: 0x28, shift: false),
        ])])
    }

    @Test func textAKeyboardCannotTypeIsPastedThenCommandV() async throws {
        let hid = FakeSimulatorHID()
        let runner = FakePhoneRunner()
        try await XcodePhoneBackend(runner: runner, hid: hid).send(.text("héllo 日本"), to: sim)
        #expect(runner.runs == [["simctl", "pbcopy", "SIM-1"]])
        #expect(runner.stdins == [Data("héllo 日本".utf8)])
        #expect(hid.sent == [.keys([PhoneKeyStroke(usage: 0x19, shift: false, command: true)])])
    }

    @Test(arguments: [
        (PhoneButton.home, UInt32(0x0C), UInt32(0x40)), (.lock, 0x0C, 0x30), (.siri, 0x0C, 0xCF),
        (.volumeUp, 0x0C, 0xE9), (.volumeDown, 0x0C, 0xEA),
    ])
    func hardwareButtonsAreConsumerUsages(button: PhoneButton, page: UInt32, usage: UInt32) async throws {
        let hid = FakeSimulatorHID()
        try await XcodePhoneBackend(runner: FakePhoneRunner(), hid: hid).send(.button(button), to: sim)
        #expect(hid.sent == [.button(page: page, usage: usage)])
    }

    /// A click in the home indicator's strip goes down on the screen's edge, so a drag up from it is iOS's
    /// swipe up (unlock, home, the App Switcher when held).
    /// The whole finger moves with its start (review): a click there stays a tap on the edge, not a flick up
    /// from it that could send the phone home.
    @Test func aClickInTheBottomStripStartsOnTheEdge() {
        var drag = PhoneEdgeSnap()
        #expect(drag.apply(.began, CGPoint(x: 0.4, y: 0.985)) == CGPoint(x: 0.4, y: 1))
        #expect(abs(drag.apply(.ended, CGPoint(x: 0.4, y: 0.5)).y - 0.515) < 1e-9)
        var click = PhoneEdgeSnap()
        #expect(click.apply(.began, CGPoint(x: 0.4, y: 0.975)) == CGPoint(x: 0.4, y: 1))
        #expect(click.apply(.ended, CGPoint(x: 0.4, y: 0.975)) == CGPoint(x: 0.4, y: 1))
        // The home indicator's strip is the band: 32 of 874 pt up still starts on the edge; a tab bar's
        // buttons (50 pt up and higher) stay where they are tapped.
        var mouse = PhoneEdgeSnap()
        #expect(mouse.apply(.began, CGPoint(x: 0.4, y: 1 - 32.0 / 874)) == CGPoint(x: 0.4, y: 1))
        _ = mouse.apply(.ended, CGPoint(x: 0.4, y: 0.5))
        let tabBar = CGPoint(x: 0.4, y: 1 - 50.0 / 874)
        #expect(mouse.apply(.began, tabBar) == tabBar)
        _ = mouse.apply(.ended, tabBar)
        // Higher up, and the next finger after an edge one, a touch stays where it lands.
        #expect(click.apply(.began, CGPoint(x: 0.4, y: 0.5)) == CGPoint(x: 0.4, y: 0.5))
        #expect(click.apply(.ended, CGPoint(x: 0.4, y: 0.6)) == CGPoint(x: 0.4, y: 0.6))
    }

    /// The App Switcher (the recent apps' cards) is Home pressed twice, as Simulator's Device > App Switcher.
    @Test func appSwitchIsHomeTwice() async throws {
        let hid = FakeSimulatorHID()
        try await XcodePhoneBackend(runner: FakePhoneRunner(), hid: hid).send(.button(.appSwitch), to: sim)
        #expect(hid.sent == [.button(page: 0x0C, usage: 0x40), .button(page: 0x0C, usage: 0x40)])
    }

    @Test func androidOnlyButtonsAreRefusedOnIOS() async {
        let backend = XcodePhoneBackend(runner: FakePhoneRunner(), hid: FakeSimulatorHID())
        await #expect(throws: PhoneError.unsupported(mode: .simulator, what: "the back button")) {
            try await backend.send(.button(.back), to: sim)
        }
    }

    @Test func withHIDTheSimulatorOffersTouchKeysAndButtons() {
        let device = PhoneDevice(id: sim, name: "iPhone", model: "iPhone 17", osVersion: "iOS 26.5", state: .ready)
        let live = XcodePhoneBackend(runner: FakePhoneRunner(), hid: FakeSimulatorHID()).capabilities(for: device)
        #expect(live.isSuperset(of: [.touch, .keyboard, .buttons, .liveScreen]))
        let still = XcodePhoneBackend(runner: FakePhoneRunner()).capabilities(for: device)
        #expect(still.isDisjoint(with: [.touch, .keyboard, .buttons, .liveScreen]))
    }

    @Test func aClickInTheTabMapsThroughTheAspectFitScreen() {
        // A 400x800 pt phone drawn into a 300x300 view: 150 wide, centered.
        let map = PhoneScreenMapping(screen: CGSize(width: 400, height: 800), view: CGSize(width: 300, height: 300))
        #expect(map.drawnRect == CGRect(x: 75, y: 0, width: 150, height: 300))
        // AppKit points are bottom-left; the top-left of the screen is at y = 300.
        #expect(map.normalized(viewPoint: CGPoint(x: 75, y: 300)) == CGPoint(x: 0, y: 0))
        #expect(map.normalized(viewPoint: CGPoint(x: 150, y: 150)) == CGPoint(x: 0.5, y: 0.5))
        #expect(map.normalized(viewPoint: CGPoint(x: 10, y: 150)) == nil)
        #expect(map.devicePoint(viewPoint: CGPoint(x: 150, y: 75)) == PhonePoint(x: 200, y: 600))
    }

    @Test func macKeysMapToHIDUsages() {
        #expect(PhoneKeyboard().usage(forMacKeyCode: 36) == 0x28) // Return
        #expect(PhoneKeyboard().usage(forMacKeyCode: 51) == 0x2A) // Delete
        #expect(PhoneKeyboard().usage(forMacKeyCode: 123) == 0x50) // Left arrow
        #expect(PhoneKeyboard().usage(forMacKeyCode: 0) == 0x04) // a
        #expect(PhoneKeyboard().usage(forMacKeyCode: 9999) == nil)
        #expect(PhoneKeyboard().usage(forMacKeyCode: 56) == 0xE1) // left Shift
        #expect(PhoneKeyboard().usage(forMacKeyCode: 61) == 0xE6) // right Option
        #expect(PhoneKeyboard().usage(forMacKeyCode: 55) == nil) // Command stays with cmux
    }

    /// Shift used to never reach the simulator (the screen had no `flagsChanged`), so a capital typed
    /// in the Mac's phone tab arrived lowercase. Each Shift key goes down and up on the phone, and
    /// releasing one while the other still holds the flag still sends its release.
    @MainActor @Test func shiftKeysReachThePhoneAndAreReleased() throws {
        let view = PhoneScreenView(frame: NSRect(x: 0, y: 0, width: 300, height: 600))
        var keys: [String] = []
        view.onKey = { code, down in
            keys.append("\(code)\(down ? "v" : "^")")
            return true
        }
        func flags(_ code: UInt16, _ modifiers: NSEvent.ModifierFlags) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                          windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                                          isARepeat: false, keyCode: code))
        }
        view.flagsChanged(with: try flags(56, .shift)) // left Shift down
        view.flagsChanged(with: try flags(60, .shift)) // right Shift down
        view.flagsChanged(with: try flags(60, .shift)) // right Shift up; the left one keeps the flag
        view.flagsChanged(with: try flags(56, [])) // left Shift up
        view.flagsChanged(with: try flags(55, .command)) // Command: not the phone's
        #expect(keys == ["56v", "60v", "60^", "56^"])
    }

    /// A smooth mouse's 3 pt steps add up to one real swipe; alone, each was a tap that opened a Settings row.
    @Test func smoothWheelStepsMakeSwipesNotTaps() {
        var carry = PhoneWheelCarry()
        let step = CGPoint(x: 0, y: 3.0 / 600) // 3 pt on a 600 pt screen
        var sent: [CGPoint] = []
        for _ in 0..<10 { if let swipe = carry.add(step) { sent.append(swipe) } }
        #expect(sent.count == 1)
        #expect(sent.allSatisfy { $0.y >= PhoneWheelCarry.shortest })
        // A mouse-wheel notch (one line, about a list row) is a swipe at once.
        #expect(carry.add(CGPoint(x: 0, y: 40.0 / 600)) != nil)
    }

    /// A shut down phone is its empty outline: a click on it boots the phone (the tab's Boot), never a touch.
    @MainActor @Test func aClickOnTheEmptyOutlineBootsNotTouches() throws {
        let view = PhoneScreenView(frame: NSRect(x: 0, y: 0, width: 300, height: 600))
        var idle = 0
        var touches = 0
        view.onIdleClick = { idle += 1 }
        view.onTouch = { _, _ in touches += 1 }
        func click(_ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: x, y: y), modifierFlags: [],
                                            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0,
                                            clickCount: 1, pressure: 1))
        }
        view.mouseDown(with: try click(150, 300))
        view.mouseDown(with: try click(2, 2)) // beside the outline: nothing
        #expect(idle == 1)
        #expect(touches == 0)
    }

    /// A modifier still held when the screen loses focus is released on the phone, never left stuck.
    @MainActor @Test func aHeldShiftIsReleasedWhenTheScreenLosesFocus() throws {
        let view = PhoneScreenView(frame: NSRect(x: 0, y: 0, width: 300, height: 600))
        var keys: [String] = []
        view.onKey = { code, down in
            keys.append("\(code)\(down ? "v" : "^")")
            return true
        }
        let down = try #require(NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: .shift, timestamp: 0,
                                                 windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                                                 isARepeat: false, keyCode: 56))
        view.flagsChanged(with: down)
        _ = view.resignFirstResponder()
        #expect(keys == ["56v", "56^"])
    }
}
