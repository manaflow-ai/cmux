import AppKit
@testable import CmuxNextApp
import CmuxNextFocusUI
@testable import CmuxNextHomeEngine
import CmuxNextHostedChief
import CmuxNextTestSupport
import Foundation
import Testing

/// cmux issue 66881: after Take Over, the Chief's screen in the chat's popup is the computer's keyboard. Home's
/// message box (the chat's primary input) took every printable key the screen had, since the screen was not a
/// text input; while the person drives it owns the keys, and Paste types the Mac's clipboard there.
@MainActor @Suite(.serialized, .closesItsWindows) struct HomeChiefComputerTakeOverInputTests {
    /// Home's message box, beside the screen in one window.
    private final class MessageBox: PrimaryInputTarget {
        let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
        var primaryInputView: NSView? { field }
        func primaryInputShouldTakeKeyboard(from responder: NSResponder?) -> Bool { true }
    }

    private static func window(_ views: NSView...) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        for view in views { window.contentView?.addSubview(view) }
        return window
    }

    @Test func theScreenKeepsTheKeysFromTheMessageBoxOnlyWhileThePersonDrives() throws {
        let screen = HomeChiefComputerScreenView(frame: NSRect(x: 0, y: 40, width: 320, height: 200))
        let box = MessageBox()
        let window = Self.window(screen, box.field)
        defer { window.close() }
        var sent: [HomeChiefComputerInput] = []
        screen.input = { sent.append($0) }
        #expect(window.makeFirstResponder(screen))
        #expect(window.firstResponder?.ownsTypedText == true, "the driven screen is where the person types")
        #expect(!box.acceptsRedirectedTyping, "a printable key stays on the screen, not in the message box")
        let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                   context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0)
        screen.keyDown(with: try #require(key))
        #expect(sent == [.type("a")])
        // The Chief drives again: the screen gives the keys back.
        screen.input = nil
        #expect(window.firstResponder !== screen)
        #expect(!screen.ownsTypedKeys && !screen.acceptsFirstResponder)
        #expect(box.acceptsRedirectedTyping)
    }

    /// Whether this process reaches a pasteboard server: without one every write fails and every read returns nil.
    nonisolated private static let hasPasteboard: Bool = {
        let board = NSPasteboard(name: NSPasteboard.Name("cmux-66881-probe-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        return board.setString("probe", forType: .string) && board.string(forType: .string) == "probe"
    }()

    /// What a paste sends, on every host: needs no pasteboard server.
    @Test func pastedTextGoesToTheComputerOnlyWhileThePersonDrives() {
        let screen = HomeChiefComputerScreenView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        screen.paste(text: "one\r\ntwo")  // the Chief drives: nothing goes
        var sent: [HomeChiefComputerInput] = []
        screen.input = { sent.append($0) }
        #expect(sent.isEmpty)
        screen.paste(text: "one\r\ntwo")
        #expect(sent == [.type("one\ntwo")], "Mac line ends become the computer's")
        screen.paste(text: nil)
        screen.paste(text: "")
        #expect(sent.count == 1, "an empty clipboard types nothing")
    }

    @Test(.enabled(if: hasPasteboard, "needs a pasteboard server"))
    func pasteTypesTheMacsClipboardOnTheComputer() {
        let screen = HomeChiefComputerScreenView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        let board = NSPasteboard(name: NSPasteboard.Name("cmux-66881-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setString("one\r\ntwo", forType: .string)
        screen.paste(from: board)  // the Chief drives: nothing goes
        var sent: [HomeChiefComputerInput] = []
        screen.input = { sent.append($0) }
        screen.paste(from: board)
        #expect(sent == [.type("one\ntwo")], "Mac line ends become the computer's")
        board.clearContents()
        screen.paste(from: board)
        #expect(sent.count == 1, "an empty clipboard types nothing")
    }

    /// The machine's `cmux-cua` (checked on a Cloud machine, cmux-cua 0.8.12) refuses xdotool's `Prior`, `Next` and
    /// punctuation keysyms such as `apostrophe` or `question` ("Unknown key"), so those keys did nothing there.
    @Test func keysReachACloudMachineByTheNamesItsDriverKnows() throws {
        #expect(HomeChiefComputerRoute.machineKey("Return") == "return")
        #expect(HomeChiefComputerRoute.machineKey("BackSpace") == "backspace")
        #expect(HomeChiefComputerRoute.machineKey("Prior") == "pageup")
        #expect(HomeChiefComputerRoute.machineKey("Next") == "pagedown")
        #expect(HomeChiefComputerRoute.machineKey("apostrophe") == "'")
        #expect(HomeChiefComputerRoute.machineKey("bracketleft") == "[")
        #expect(HomeChiefComputerRoute.machineKey("space") == "space")
        #expect(HomeChiefComputerRoute.machineKey("ctrl") == "ctrl")
        let chord = try #require(HomeChiefComputerRoute.machineInputCommand(.key("ctrl+shift+question")))
        #expect(chord.hasSuffix(#"cua_win '' hotkey '{"keys":["ctrl","shift","?"]}'"#))
        let page = try #require(HomeChiefComputerRoute.machineInputCommand(.key("Next")))
        #expect(page.hasSuffix(#"cua_win '' press_key '{"key":"pagedown"}'"#))
    }

    /// The bar's computer is the Chief's own: the app makes a control source for no Cloud machine since the
    /// Cloud v1 removal (``AppServices/chiefComputerControlSource(agent:machine:)``).
    @Test func popupControlBarWiresWithoutOpeningTheSettingsPopover() {
        let services = ChiefComputerControlTests.services()
        let conversation = "conv-\(UUID().uuidString.prefix(8).lowercased())"
        let popup = HomeChiefComputerPopup()
        #expect(popup.controlBar.source == nil)
        ChiefComputerWiring.followControl(nil, popup: popup, host: services, conversation: conversation)
        #expect(popup.controlBar.source != nil, "Take Over bar wires on the popup even before the settings popover opens")
    }
}
