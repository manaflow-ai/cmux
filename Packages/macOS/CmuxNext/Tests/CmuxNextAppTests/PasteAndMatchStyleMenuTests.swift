import AppKit
import CmuxNextActions
import CmuxNextCompat
@testable import CmuxNextApp
import CmuxNextBrowser
import CmuxNextFocus
import CmuxNextTestSupport
import Testing

/// Cmd+Shift+V is Edit > Paste and Match Style (Lawrence 2026-10-20: "Command+Shift+V
/// works to paste things as just raw text in the iMessage UI"). The item sends
/// `pasteAsPlainText(_:)` down the responder chain, so every text input (the Home
/// message box, the agent chat's web composer, search fields) pastes plain text,
/// and Cmd+V stays Paste.
@MainActor @Suite(.closesItsWindows) struct PasteAndMatchStyleMenuTests {
    @MainActor private final class Probe: NSView {
        var runs: [String] = []
        @objc func pasteAsPlainText(_ sender: Any?) { runs.append("plain") }
        @objc func paste(_ sender: Any?) { runs.append("paste") }
    }

    /// Chromium's page view (`RenderWidgetHostViewCocoa`): it answers Chrome's
    /// `pasteAndMatchStyle:`, never AppKit's `pasteAsPlainText:`.
    @MainActor private final class ChromiumPageProbe: NSView {
        var runs: [String] = []
        override var acceptsFirstResponder: Bool { true }
        @objc func pasteAndMatchStyle(_ sender: Any?) { runs.append("matchStyle") }
    }

    /// A page view with nothing to paste into: it validates Chrome's selector off, as
    /// `RenderWidgetHostViewCocoa` does where Chrome disables Paste and Match Style.
    @MainActor private final class ReadOnlyChromiumPageProbe: NSView, NSUserInterfaceValidations {
        override var acceptsFirstResponder: Bool { true }
        @objc func pasteAndMatchStyle(_ sender: Any?) {}
        func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
            item.action != Selector(("pasteAndMatchStyle:"))
        }
    }

    private func editMenu() throws -> NSMenu {
        _ = NSApplication.shared
        let bar = MainMenu.make(registry: ActionRegistry.standard())
        return try #require(bar.items.first { $0.title == Strings.menuEdit }?.submenu)
    }

    private func item(in menu: NSMenu, key: String, modifiers: NSEvent.ModifierFlags) -> NSMenuItem? {
        menu.items.first { $0.keyEquivalent == key && $0.keyEquivalentModifierMask == modifiers }
    }

    @Test func commandShiftVRunsPasteAndMatchStyleOnTheFocusedInput() throws {
        let menu = try editMenu()
        let plain = try #require(item(in: menu, key: "v", modifiers: [.command, .shift]))
        #expect(plain.title == Strings.menuPasteAndMatchStyle)
        let probe = Probe()
        let action = try #require(plain.action)
        #expect(NSApp.sendAction(action, to: probe, from: plain))
        #expect(probe.runs == ["plain"])
    }

    @Test func commandVStaysPaste() throws {
        let menu = try editMenu()
        let paste = try #require(item(in: menu, key: "v", modifiers: [.command]))
        let probe = Probe()
        #expect(NSApp.sendAction(try #require(paste.action), to: probe, from: paste))
        #expect(probe.runs == ["paste"])
    }

    /// #27619: Cmd-Shift-V in a Chromium page. The item's nil-targeted action finds no
    /// AppKit target there; the app's paste route sends Chrome's selector to the page view,
    /// with the item enabled (it did nothing before: no target, a disabled item).
    @Test func commandShiftVPastesAndMatchesStyleInAChromiumPage() throws {
        let menu = try editMenu()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let page = ChromiumPageProbe()
        window.contentView = page
        #expect(window.makeFirstResponder(page))
        let registry = ActionRegistry.standard()
        let router = KeyRouter(registry: registry) // the router holds its registry unowned
        defer { withExtendedLifetime(registry) {} }
        for modifiers: NSEvent.ModifierFlags in [[.command, .shift], [.command, .shift, .option]] {
            let plain = try #require(item(in: menu, key: "v", modifiers: modifiers))
            let action = try #require(plain.action)
            let target = try #require(router.pasteTarget(for: action, found: nil, in: window))
            #expect((target as? any NSMenuItemValidation)?.validateMenuItem(plain) == true)
            #expect(NSApp.sendAction(action, to: target, from: plain))
        }
        #expect(page.runs == ["matchStyle", "matchStyle"])
        // A text input with the keyboard keeps AppKit's selector: the route never moves its paste.
        let field = Probe()
        window.contentView = field
        #expect(window.makeFirstResponder(field))
        #expect(router.pasteTarget(for: #selector(NSTextView.pasteAsPlainText(_:)), found: field, in: window) == nil)
    }

    /// Lawrence 2026-12-03 (⇧⌘V and ⌥⇧⌘V paste plain text in the chat page): a view above the Chromium
    /// page that answers AppKit's selector (`found`) took the command, so the page pasted nothing while
    /// the item showed enabled. The page with the keyboard wins, as the first responder does in AppKit.
    @Test func theChromiumPageWithTheKeyboardWinsOverAViewAboveIt() throws {
        let menu = try editMenu()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let above = Probe(), page = ChromiumPageProbe()
        above.addSubview(page)
        window.contentView = above
        #expect(window.makeFirstResponder(page))
        let action = #selector(NSTextView.pasteAsPlainText(_:))
        #expect(ChromiumPasteAndMatchStyleRoute.chainTarget(for: action, in: window) === above)
        let registry = ActionRegistry.standard()
        let router = KeyRouter(registry: registry) // the router holds its registry unowned
        defer { withExtendedLifetime(registry) {} }
        for modifiers: NSEvent.ModifierFlags in [[.command, .shift], [.command, .shift, .option]] {
            let plain = try #require(item(in: menu, key: "v", modifiers: modifiers))
            let target = try #require(router.pasteTarget(for: action, found: above, in: window))
            #expect((target as? any NSMenuItemValidation)?.validateMenuItem(plain) == true)
            #expect(NSApp.sendAction(action, to: target, from: plain))
        }
        #expect(page.runs == ["matchStyle", "matchStyle"])
        #expect(above.runs.isEmpty)
    }

    /// The item follows the page view's own validation of Chrome's selector: disabled
    /// where Chrome disables Paste and Match Style.
    @Test func pasteAndMatchStyleIsDisabledWhereTheChromiumPageDisablesIt() throws {
        let menu = try editMenu()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let page = ReadOnlyChromiumPageProbe()
        window.contentView = page
        #expect(window.makeFirstResponder(page))
        let plain = try #require(item(in: menu, key: "v", modifiers: [.command, .shift]))
        let registry = ActionRegistry.standard()
        let router = KeyRouter(registry: registry) // the router holds its registry unowned
        defer { withExtendedLifetime(registry) {} }
        let action = try #require(plain.action)
        let target = try #require(router.pasteTarget(for: action, found: nil, in: window))
        #expect((target as? any NSMenuItemValidation)?.validateMenuItem(plain) == false)
    }

    /// Lawrence 2026-12-03: "cmd shift v and cmd option shift V should both be paste as normal text,
    /// make sure this is true in our composer and in the chat page thing". Both are this one Edit item
    /// (⌥⇧⌘V its alternate), and no app action takes either key first: in the chat composer, Home's
    /// box, a page's field and a sidebar field the key goes on to the field, then the menu.
    @Test func bothKeysAreTheMenuItemAndNoActionTakesThem() throws {
        let menu = try editMenu()
        let shift = try #require(item(in: menu, key: "v", modifiers: [.command, .shift]))
        let option = try #require(item(in: menu, key: "v", modifiers: [.command, .shift, .option]))
        #expect(option.isAlternate && option.action == shift.action && option.title == shift.title)
        #expect(menu.index(of: option) == menu.index(of: shift) + 1)
        let registry = ActionRegistry.standard()
        let router = KeyRouter(registry: registry) // the router holds its registry unowned
        defer { withExtendedLifetime(registry) {} }
        let surfaces: [(FocusState.Resolved, editing: Bool)] = [
            (.agentPage(pane: "pane_agent", tab: "tab_agent"), true),
            (.conversation(pane: "pane_home", tab: "tab_home"), true),
            (.page(pane: "pane_page", tab: "tab_page"), true),
            (.sidebarField, false),
        ]
        // With Option the V key types "◊" (U.S. layout); unmodified it is still V.
        for (flags, characters): (NSEvent.ModifierFlags, String) in [([.command, .shift], "V"), ([.command, .shift, .option], "◊")] {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 1,
                                                      windowNumber: 0, context: nil, characters: characters,
                                                      charactersIgnoringModifiers: "V", isARepeat: false, keyCode: 9))
            for (resolved, editing) in surfaces {
                var focus = FocusState()
                focus.resolved = resolved
                var facts = KeyFacts()
                facts.pageEditableFocused = editing
                let decision = router.decide(event, focus: focus, keyWindow: .content, facts: facts)
                #expect(decision == .deliver, "\(characters) on \(resolved): \(decision)")
            }
        }
    }

    @Test func pasteAndMatchStyleSitsRightBelowPaste() throws {
        let menu = try editMenu()
        let paste = try #require(item(in: menu, key: "v", modifiers: [.command]))
        let plain = try #require(item(in: menu, key: "v", modifiers: [.command, .shift]))
        #expect(menu.index(of: plain) == menu.index(of: paste) + 1)
    }
}
