import AppKit
@testable import CmuxNextTerminal
import Foundation
import Testing

/// Password prompts in NEXT (classic parity): the daemon reports a terminal's echo-off prompt, and
/// the app turns macOS secure keyboard entry on only while that terminal has focus and the app is
/// active, honoring `macos-auto-secure-input`; the badge follows `macos-secure-input-indication`.
struct TerminalSecureInputScopesTests {
    private final class View {}
    private let first = View(), second = View()
    private var a: ObjectIdentifier { ObjectIdentifier(first) }
    private var b: ObjectIdentifier { ObjectIdentifier(second) }

    @Test func aPasswordPromptWantsSecureInputOnlyWhileItsViewHasFocus() {
        var scopes = TerminalSecureInputScopes()
        #expect(!scopes.wantsSecureInput)
        scopes.update(a) { $0.passwordPrompt = true; $0.focused = false }
        #expect(!scopes.wantsSecureInput, "an unfocused prompt must not hide keys typed elsewhere")
        scopes.update(a) { $0.focused = true }
        #expect(scopes.wantsSecureInput)
        scopes.update(a) { $0.focused = false }
        #expect(!scopes.wantsSecureInput)
    }

    @Test func thePromptsEndTurnsItOffAndForgetsTheView() {
        var scopes = TerminalSecureInputScopes()
        scopes.update(a) { $0.passwordPrompt = true; $0.focused = true }
        scopes.update(a) { $0.passwordPrompt = false }
        #expect(!scopes.wantsSecureInput)
        #expect(scopes.scopes.isEmpty)
    }

    @Test func anotherViewsFocusDoesNotCount() {
        var scopes = TerminalSecureInputScopes()
        scopes.update(a) { $0.passwordPrompt = true; $0.focused = false }
        scopes.update(b) { $0.passwordPrompt = false; $0.focused = true }
        #expect(!scopes.wantsSecureInput)
        #expect(scopes.scopes.count == 1, "focus alone keeps no scope")
    }

    @Test func itIsYieldedWhileTheAppIsInactive() {
        var scopes = TerminalSecureInputScopes()
        scopes.update(a) { $0.passwordPrompt = true; $0.focused = true }
        scopes.appActive = false
        #expect(!scopes.wantsSecureInput)
        scopes.appActive = true
        #expect(scopes.wantsSecureInput)
    }

    @Test func theToggleKeybindHoldsItWithoutFocusUntilReleased() {
        var scopes = TerminalSecureInputScopes()
        scopes.update(a) { $0.manual = true }
        #expect(scopes.wantsSecureInput)
        scopes.update(b) { $0.passwordPrompt = true; $0.focused = true }
        scopes.remove(a)
        #expect(scopes.wantsSecureInput, "the focused prompt still wants it")
        scopes.remove(b)
        #expect(!scopes.wantsSecureInput)
    }

    @Test func thePolicyFollowsBothGhosttyKeys() {
        let defaults = TerminalPasswordInputPolicy()
        #expect(defaults.requestsSecureInput(passwordPrompt: true))
        #expect(defaults.showsBadge(passwordPrompt: true))
        #expect(!defaults.requestsSecureInput(passwordPrompt: false))
        #expect(!defaults.showsBadge(passwordPrompt: false))
        let off = TerminalPasswordInputPolicy(autoSecureInput: false, indication: false)
        #expect(!off.requestsSecureInput(passwordPrompt: true))
        #expect(!off.showsBadge(passwordPrompt: true))
    }

    @Test func theConfigKeysAreRead() {
        _ = GhosttyRuntime.shared
        #expect(GhosttyRuntime.passwordInputPolicy(configText: "") == TerminalPasswordInputPolicy())
        let off = GhosttyRuntime.passwordInputPolicy(
            configText: "macos-auto-secure-input = false\nmacos-secure-input-indication = false\n")
        #expect(off == TerminalPasswordInputPolicy(autoSecureInput: false, indication: false))
        #expect(GhosttyKeySupport.unsupported["macos-auto-secure-input"] == nil)
        #expect(GhosttyKeySupport.unsupported["macos-secure-input-indication"] == nil)
    }
}

/// The session end to end over a scripted IO: the daemon's `passwordInput` event shows the badge on
/// the host and is cleared when the link drops.
@MainActor @Suite(.serialized)
struct TerminalPasswordInputSessionTests {
    private static func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            try #require(ContinuousClock.now < deadline, "condition never held")
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func thePromptShowsTheBadgeAndALostLinkClearsIt() async throws {
        _ = NSApplication.shared
        _ = GhosttyRuntime.shared
        let io = ScriptedTerminalIO()
        let session = TerminalSession(io: io, ownsGeometry: false)
        session.view.frame = CGRect(x: 0, y: 0, width: 400, height: 200)
        io.send(.passwordInput(true))
        try await Self.waitUntil { session.model.isPasswordInput }
        session.view.layoutSubtreeIfNeeded()
        #expect(session.view.passwordInputBadgeText == TerminalPasswordInputBadge.text)
        io.send(.status(.disconnected(.connectionLost, reconnecting: true)))
        try await Self.waitUntil { !session.model.isPasswordInput }
        session.view.layoutSubtreeIfNeeded()
        #expect(session.view.passwordInputBadgeText == nil)
        session.close()
    }
}
