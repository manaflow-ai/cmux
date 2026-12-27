import Carbon.HIToolbox
import CmuxNextDictation
import CmuxNextSettings
import CmuxNextTestSupport
import CoreGraphics
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// The mic's hand-off to the dictation app `agentPane.dictationSource` names
/// (``AgentPaneDictationHandoff``): resolves each app's native trigger (URL scheme, configured
/// shortcut, or real macOS default), launches closed apps in the background, and only runs for
/// an app this Mac has on a real person gesture.
@MainActor struct AgentPaneDictationHandoffTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private final class Recorded {
        var triggers: [AgentPaneDictationHandoff.Trigger] = []
        var openedURLs: [URL] = []
        var launchedApps: [URL] = []
        var system = 0
        var stops = 0
    }

    private func handoff(
        installed: Set<String> = ["com.openai.codex"],
        running: Set<String>? = nil,
        mayPost: Bool = true,
        files: [String: String] = [:],
        recorded: Recorded,
    ) -> AgentPaneDictationHandoff {
        let runningApps = running ?? installed
        var handoff = AgentPaneDictationHandoff()
        handoff.installedURL = { installed.contains($0) ? URL(fileURLWithPath: "/Applications/\($0).app") : nil }
        handoff.isRunning = { runningApps.contains($0) }
        handoff.launchInBackground = { url in
            recorded.launchedApps.append(url)
            return true
        }
        handoff.openURLInBackground = { url in
            recorded.openedURLs.append(url)
            return true
        }
        handoff.homeDirectory = { URL(fileURLWithPath: "/Users/test", isDirectory: true) }
        handoff.environment = { [:] }
        handoff.readConfigFile = { url in files[url.path].map { Data($0.utf8) } }
        handoff.sleep = { _ in }
        handoff.mayPost = { mayPost }
        handoff.postTrigger = { trigger in
            recorded.triggers.append(trigger)
            return true
        }
        handoff.systemDictation = { recorded.system += 1 }
        handoff.stopOwnDictation = { recorded.stops += 1 }
        return handoff
    }

    private func setting(_ source: AgentPaneDictationSource, shortcut: String = "") -> AgentPaneComposerSetting {
        var setting = AgentPaneComposerSetting()
        setting.dictationSource = source
        setting.dictationShortcut = shortcut
        return setting
    }

    @Test func cmuxKeepsItsOwnDictation() async {
        let recorded = Recorded()
        #expect(await handoff(recorded: recorded).handOff(setting(.cmux)) == .ownDictation)
        #expect(recorded.triggers.isEmpty && recorded.system == 0)
    }

    @Test func chatGPTDefaultsToOptionSpaceWhenUnconfigured() async {
        let recorded = Recorded()
        #expect(await handoff(recorded: recorded).handOff(setting(.chatgpt)) == nil)
        #expect(recorded.triggers == [.chord(keyCode: CGKeyCode(kVK_Space), modifiers: .option)])
    }

    @Test func chatGPTPrefersConfiguredGlobalDictationFromKeybindings() async {
        let recorded = Recorded()
        let keybindings = """
        [
          {"command": "openAvatarOverlay", "key": "Alt+Space"},
          {"command": "globalDictationSingleTap", "key": "Control+Shift+D"}
        ]
        """
        let sut = handoff(files: ["/Users/test/.codex/keybindings.json": keybindings], recorded: recorded)
        #expect(await sut.handOff(setting(.chatgpt)) == nil)
        #expect(recorded.triggers == [.chord(keyCode: CGKeyCode(kVK_ANSI_D), modifiers: [.control, .shift])])
    }

    @Test func chatGPTSupportsBareModifierGlobalDictation() async {
        let recorded = Recorded()
        let globalState = #"{"globalDictationToggleHotkey": "RightOption", "globalDictationHotkey": "Fn"}"#
        let sut = handoff(files: ["/Users/test/.codex/.codex-global-state.json": globalState], recorded: recorded)
        #expect(await sut.handOff(setting(.chatgpt)) == nil)
        #expect(recorded.triggers == [.bareModifier(keyCode: CGKeyCode(kVK_RightOption), flag: .maskAlternate)])
    }

    @Test func chatGPTUnboundOverlayWithNoGlobalDictationReportsNotConfigured() async {
        let recorded = Recorded()
        let keybindings = #"[{"command": "openAvatarOverlay", "key": null}]"#
        let sut = handoff(files: ["/Users/test/.codex/keybindings.json": keybindings], recorded: recorded)
        #expect(await sut.handOff(setting(.chatgpt)) == .notConfigured)
        #expect(recorded.triggers.isEmpty)
    }

    @Test func claudeDefaultsToDoubleTapOption() async {
        let recorded = Recorded()
        let sut = handoff(installed: ["com.anthropic.claudefordesktop"], recorded: recorded)
        #expect(await sut.handOff(setting(.claude)) == nil)
        #expect(recorded.triggers == [.doubleTapModifier(keyCode: CGKeyCode(kVK_Option), flag: .maskAlternate)])
    }

    @Test func claudePrefersQuickEntryVoiceDictationWhenEnabled() async {
        let recorded = Recorded()
        let config = #"{"preferences": {"quickEntryShortcut": "double-tap-option", "quickEntryDictationShortcut": "capslock"}}"#
        let sut = handoff(
            installed: ["com.anthropic.claudefordesktop"],
            files: ["/Users/test/Library/Application Support/Claude/config.json": config],
            recorded: recorded,
        )
        #expect(await sut.handOff(setting(.claude)) == nil)
        #expect(recorded.triggers == [.bareModifier(keyCode: CGKeyCode(kVK_CapsLock), flag: .maskAlphaShift)])
    }

    @Test func claudeReportsNotConfiguredWhenShortcutsAreOff() async {
        let recorded = Recorded()
        let config = #"{"preferences": {"quickEntryShortcut": "off", "quickEntryDictationShortcut": "off"}}"#
        let sut = handoff(
            installed: ["com.anthropic.claudefordesktop"],
            files: ["/Users/test/Library/Application Support/Claude/config.json": config],
            recorded: recorded,
        )
        #expect(await sut.handOff(setting(.claude)) == .notConfigured)
        #expect(recorded.triggers.isEmpty)
    }

    @Test func superwhisperUsesURLSchemeWithoutAccessibility() async {
        let recorded = Recorded()
        let sut = handoff(
            installed: ["com.superduper.superwhisper"],
            running: [],
            mayPost: false,
            recorded: recorded,
        )
        #expect(await sut.handOff(setting(.superwhisper)) == nil)
        #expect(recorded.openedURLs.map(\.absoluteString) == ["superwhisper://record"])
        #expect(recorded.triggers.isEmpty)
    }

    @Test func wisprFlowDefaultsToFnSpace() async {
        let recorded = Recorded()
        let sut = handoff(installed: ["com.electron.wispr-flow"], recorded: recorded)
        #expect(await sut.handOff(setting(.wisprFlow)) == nil)
        #expect(recorded.triggers == [.chord(keyCode: CGKeyCode(kVK_Space), modifiers: .function)])
    }

    @Test func closedAppLaunchesInBackgroundBeforePosting() async {
        let recorded = Recorded()
        let sut = handoff(installed: ["com.openai.codex"], running: [], recorded: recorded)
        #expect(await sut.handOff(setting(.chatgpt)) == nil)
        #expect(recorded.launchedApps.map(\.path) == ["/Applications/com.openai.codex.app"])
        #expect(recorded.triggers.count == 1)
    }

    @Test func thePersonsChordWins() async {
        let recorded = Recorded()
        #expect(await handoff(recorded: recorded).handOff(setting(.chatgpt, shortcut: "ctrl+opt+d")) == nil)
        #expect(recorded.triggers == [.chord(keyCode: CGKeyCode(kVK_ANSI_D), modifiers: [.control, .option])])
    }

    @Test func macOSStartsSystemDictation() async {
        let recorded = Recorded()
        #expect(await handoff(installed: [], recorded: recorded).handOff(setting(.macos)) == nil)
        #expect(recorded.system == 1 && recorded.triggers.isEmpty)
    }

    @Test func anAppThisMacLacksIsRefused() async {
        let recorded = Recorded()
        #expect(await handoff(recorded: recorded).handOff(setting(.wisprFlow)) == .notInstalled)
        #expect(recorded.triggers.isEmpty)
    }

    @Test func withoutAccessibilityNothingIsPostedOrLaunched() async {
        let recorded = Recorded()
        #expect(await handoff(running: [], mayPost: false, recorded: recorded).handOff(setting(.chatgpt)) == .noAccessibility)
        #expect(recorded.triggers.isEmpty)
        #expect(recorded.launchedApps.isEmpty)
    }

    @Test func sourcesListOnlyInstalledApps() {
        let recorded = Recorded()
        let sources = handoff(installed: ["com.openai.chat", "com.electron.wispr-flow"], recorded: recorded).sources()
        #expect(sources.map { $0["id"] as? String } == ["chatgpt", "wisprFlow"])
        #expect(sources.first?["bundleId"] as? String == "com.openai.chat")
    }

    @Test func everyDefaultChordParsesToAKey() {
        for app in AgentPaneDictationHandoff.apps {
            let chord = AgentPaneDictationShortcut(app.shortcut)
            #expect(chord != nil)
            #expect(chord.flatMap { AgentPaneDictationHandoff.keyCode($0.key) } != nil)
        }
    }

    @Test func thePageCallsItWithNoKeys() {
        #expect(AgentPaneRequest(body: ["method": "dictation.handoff", "params": ["keys": "cmd+q"]]) == .dictationHandoff)
        #expect(AgentPaneRequest(body: ["method": "dictation.sources"]) == .dictationSources)
        #expect(AgentPageOps.methods["dictation.handoff"] == "dictation.handoff")
        #expect(AgentPageOps.methods["dictation.sources"] == "dictation.sources")
    }

    @Test(arguments: ["cmux", "macos", "chatgpt", "wisprFlow"])
    func eachSourceWritesTheKey(_ source: String) {
        let request = AgentPaneRequest(body: ["method": "pane.setDictationSource", "params": ["source": source]])
        #expect(request == .displaySetting(path: ["agentPane", "dictationSource"], value: .string(source)))
    }

    @Test func anyOtherSourceIsRefused() {
        for params: [String: Any] in [["source": "ChatGPT"], ["source": "siri"], ["source": true], [:]] {
            let request = AgentPaneRequest(body: ["method": "pane.setDictationSource", "params": params])
            #expect(request == .unsupported("pane.setDictationSource"))
        }
    }

    /// A dictation app's icon is drawn only once `dictation.sources` listed it (this Mac has it):
    /// a page can't learn from an icon ask whether an app is installed.
    @Test func onlyListedDictationAppsHaveAnIcon() throws {
        let suite = "dictation-icons-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let icons = AttachmentSourceIcons(defaults: defaults, ownBundleId: "com.cmuxterm.test")
        #expect(icons.dataURL("com.apple.finder") == nil)
        icons.noteDictationApps(["com.apple.finder"])
        #expect(icons.dataURL("com.apple.finder")?.hasPrefix("data:image/png;base64,") == true)
    }

    @Test func aShortcutFailureReachesThePage() {
        let event = AgentPageEvent.dictationHandoff(failure: AgentPaneDictationHandoff.code(.noAccessibility))
        #expect(event.kind == "dictationHandoff")
        #expect(event.value.value(at: ["code"])?.stringValue == "dictation.accessibility")
    }

    /// The hand-off posts keys into the app in front: page script, or a gesture only the page saw,
    /// gets nothing posted; the person's own click or native context menu pick goes through, once.
    @Test func theHandoffNeedsAUserGesture() async {
        let recorded = Recorded()
        let model = AgentPaneModel(host: NoHost())
        model.dictationHandoff = handoff(recorded: recorded)
        model.composer = setting(.chatgpt)
        let refused = await model.respond(to: .dictationHandoff, userGesture: false)
        #expect(refused["ok"] as? Bool != true)
        let pageOnly = await model.respond(to: .dictationHandoff, userGesture: true)
        #expect(pageOnly["ok"] as? Bool != true)
        #expect(recorded.triggers.isEmpty)
        // A key press elsewhere leaves a generic credit, not a click/menu pick: refused.
        model.transport.gestures.record()
        _ = await model.respond(to: .dictationHandoff, userGesture: true)
        #expect(recorded.triggers.isEmpty)
        // The person's own click in the pane is spent once.
        model.transport.gestures.record(click: true)
        _ = await model.respond(to: .dictationHandoff, userGesture: true)
        #expect(recorded.triggers.count == 1)
        _ = await model.respond(to: .dictationHandoff, userGesture: true)
        #expect(recorded.triggers.count == 1)
        // A real person native context menu pick also authorizes one hand-off, without granting
        // permission-answer click authority (`hasFreshAnswerGesture` stays false).
        model.transport.gestures.recordMenuPick()
        #expect(!model.transport.gestures.hasFreshAnswerGesture)
        _ = await model.respond(to: .dictationHandoff, userGesture: true)
        #expect(recorded.triggers.count == 2)
        _ = await model.respond(to: .dictationHandoff, userGesture: true)
        #expect(recorded.triggers.count == 2)
    }

    @Test func setDictationSourceUpdatesModelEagerlyBeforeHandoff() async {
        let recorded = Recorded()
        let model = AgentPaneModel(host: NoHost())
        model.dictationHandoff = handoff(installed: ["com.openai.codex"], recorded: recorded)
        model.composer = setting(.cmux)
        model.transport.gestures.recordMenuPick()
        _ = await model.respond(
            to: .displaySetting(path: AgentPaneComposerSetting.dictationSourcePath, value: .string("chatgpt")),
            userGesture: true,
        )
        #expect(model.composer.dictationSource == .chatgpt)
        let reply = await model.respond(to: .dictationHandoff, userGesture: true)
        #expect(reply["ok"] as? Bool == true)
        #expect(recorded.triggers.count == 1)
    }

    /// A hand-off ends cmux's own dictation first (in any pane): one listener at a time.
    @Test func aHandoffEndsCmuxsOwnDictationFirst() async {
        let recorded = Recorded()
        let sut = handoff(recorded: recorded)
        #expect(await sut.handOff(setting(.chatgpt)) == nil)
        #expect(await sut.handOff(setting(.macos)) == nil)
        #expect(recorded.stops == 2)
        // Nothing to hand off to: cmux's own session is left alone.
        #expect(await sut.handOff(setting(.cmux)) == .ownDictation)
        #expect(await sut.handOff(setting(.wisprFlow)) == .notInstalled)
        #expect(recorded.stops == 2)
    }

    /// Home's or a terminal's dictation holds the microphone through the app's claims: the
    /// hand-off's yield stops it too, keeping its words, and leaves the microphone to no one.
    @Test func aYieldStopsWhoeverHoldsTheMicrophone() {
        let claims = DictationMicrophoneClaims()
        let home = NSObject()
        var stopped = 0
        claims.claim(home) { stopped += 1 }
        claims.yield()
        #expect(stopped == 1)
        #expect(!claims.isHeld(by: home))
        claims.yield()
        #expect(stopped == 1)
    }

    /// A chord the person set that does not parse is refused, never swapped for the app's default.
    @Test func aBadChordIsRefusedNotReplaced() async {
        let recorded = Recorded()
        #expect(await handoff(recorded: recorded).handOff(setting(.chatgpt, shortcut: "ctrl+")) == .badShortcut)
        #expect(recorded.triggers.isEmpty)
    }
}
