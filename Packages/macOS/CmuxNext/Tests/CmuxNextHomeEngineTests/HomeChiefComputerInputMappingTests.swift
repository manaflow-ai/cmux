@testable import CmuxNextHostedChief
import AppKit
@testable import CmuxNextHomeEngine
import Testing

/// How the expanded page's computer screen maps the person's pointer and keys to the computer's input.
@MainActor struct HomeChiefComputerInputMappingTests {
    @Test func screenPixelsFollowTheAspectFitFrame() {
        let view = CGSize(width: 320, height: 240)  // a 16:10 frame letterboxed top and bottom
        let image = CGSize(width: 1280, height: 800)
        #expect(HomeChiefComputerScreenView.pixel(at: CGPoint(x: 0, y: 0), in: view, image: image) == nil, "in the letterbox")
        let top = HomeChiefComputerScreenView.pixel(at: CGPoint(x: 0, y: 20), in: view, image: image)
        #expect(top?.x == 0 && top?.y == 0)
        let middle = HomeChiefComputerScreenView.pixel(at: CGPoint(x: 160, y: 120), in: view, image: image)
        #expect(middle?.x == 640 && middle?.y == 400)
        #expect(HomeChiefComputerScreenView.pixel(at: CGPoint(x: 320, y: 120), in: view, image: image) == nil)
        let click = HomeChiefComputerScreenView.press(from: (5, 6), startPoint: .zero, to: (7, 8), endPoint: CGPoint(x: 2, y: 2), button: 1, count: 2)
        #expect(click == .click(x: 5, y: 6, button: 1, count: 2))
        let drag = HomeChiefComputerScreenView.press(from: (5, 6), startPoint: .zero, to: (70, 80), endPoint: CGPoint(x: 20, y: 0), button: 1, count: 1)
        #expect(drag == .drag(fromX: 5, fromY: 6, toX: 70, toY: 80))
        let wheel = HomeChiefComputerScreenView.scrollSteps(delta: 3, carried: 0, precise: false)
        #expect(wheel.steps == 3)
        let first = HomeChiefComputerScreenView.scrollSteps(delta: -10, carried: 0, precise: true)
        #expect(first.steps == 0)
        let second = HomeChiefComputerScreenView.scrollSteps(delta: -20, carried: first.carried, precise: true)
        #expect(second.steps == -1)
    }

    @Test func keysBecomeTextOrXdotoolNames() {
        func key(_ code: UInt16, _ characters: String, _ bare: String? = nil, _ modifiers: NSEvent.ModifierFlags = []) -> HomeChiefComputerInput? {
            HomeChiefComputerKeys.input(keyCode: code, characters: characters, bare: bare ?? characters, modifiers: modifiers)
        }
        #expect(key(0, "a") == .type("a"))
        #expect(key(0, "A", "a", .shift) == .type("A"))
        #expect(key(36, "\r") == .key("Return"))
        #expect(key(123, "\u{F702}", nil, .shift) == .key("shift+Left"))
        #expect(key(37, "l", "l", .command) == .key("ctrl+l"), "Command stands for Control on the computer")
        #expect(key(8, "\u{3}", "c", .control) == .key("ctrl+c"))
        #expect(key(44, "÷", "/", .option) == .type("÷"), "Option-composed text is typed, not a chord")
        #expect(key(37, "@", "l", .option) == .type("@"), "@ on a German layout (Option-L) types @")
        #expect(key(123, "\u{F702}", nil, .option) == .key("alt+Left"), "Option with a named key stays a chord")
        #expect(key(32, "", "u", .option) == nil, "a dead key sends nothing until it composes")
        #expect(key(44, "?", "?", [.command, .shift]) == .key("ctrl+shift+question"), "Shift+punctuation chords have a name")
        #expect(key(18, "!", "!", [.control, .shift]) == .key("ctrl+shift+exclam"))
        #expect(key(37, "¬", "l", [.command, .option]) == .key("ctrl+alt+l"), "Command keeps Option a chord")
        #expect(key(53, "\u{1B}") == .key("Escape"))
        #expect(key(99, "\u{1}") == .key("F3"))
        #expect(key(55, "") == nil, "a bare modifier sends nothing")
    }
}
