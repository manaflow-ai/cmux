import CmuxNextDictation
import CmuxNextSettings
import CmuxNextTestSupport
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// The mic's hand-off to macOS Dictation when `agentPane.dictationSource` is `.macos`
/// (``AgentPaneDictationHandoff``).
@MainActor struct AgentPaneDictationHandoffTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private final class Calls { var system = 0; var stops = 0 }

    private func handoff(calls: Calls) -> AgentPaneDictationHandoff {
        var handoff = AgentPaneDictationHandoff()
        handoff.systemDictation = { calls.system += 1 }
        handoff.stopOwnDictation = { calls.stops += 1 }
        return handoff
    }

    private func setting(_ source: AgentPaneDictationSource) -> AgentPaneComposerSetting {
        var setting = AgentPaneComposerSetting()
        setting.dictationSource = source
        return setting
    }

    @Test func cmuxKeepsItsOwnDictation() {
        let calls = Calls()
        #expect(handoff(calls: calls).handOff(setting(.cmux)) == .ownDictation)
        #expect(calls.system == 0 && calls.stops == 0)
    }

    @Test func macOSStartsSystemDictation() {
        let calls = Calls()
        #expect(handoff(calls: calls).handOff(setting(.macos)) == nil)
        #expect(calls.system == 1 && calls.stops == 1)
    }

    @Test func sourcesReturnsEmptyList() {
        let calls = Calls()
        #expect(handoff(calls: calls).sources().isEmpty)
    }

    @Test func thePageCallsHandoffAndSources() {
        #expect(AgentPaneRequest(body: ["method": "dictation.handoff", "params": ["keys": "cmd+q"]]) == .dictationHandoff)
        #expect(AgentPaneRequest(body: ["method": "dictation.sources"]) == .dictationSources)
        #expect(AgentPageOps.methods["dictation.handoff"] == "dictation.handoff")
        #expect(AgentPageOps.methods["dictation.sources"] == "dictation.sources")
    }

    @Test(arguments: ["cmux", "macos"])
    func eachRealSourceWritesTheKey(_ source: String) {
        let request = AgentPaneRequest(body: ["method": "pane.setDictationSource", "params": ["source": source]])
        #expect(request == .displaySetting(path: ["agentPane", "dictationSource"], value: .string(source)))
    }

    @Test func removedAndUnknownSourcesAreRefused() {
        for params: [String: Any] in [
            ["source": "chatgpt"],
            ["source": "claude"],
            ["source": "gemini"],
            ["source": "wisprFlow"],
            ["source": "superwhisper"],
            ["source": "ChatGPT"],
            ["source": "siri"],
            ["source": true],
            [:],
        ] {
            let request = AgentPaneRequest(body: ["method": "pane.setDictationSource", "params": params])
            #expect(request == .unsupported("pane.setDictationSource"))
        }
    }

    @Test func aShortcutFailureReachesThePage() {
        let event = AgentPageEvent.dictationHandoff(failure: AgentPaneDictationHandoff.code(.notPersons))
        #expect(event.kind == "dictationHandoff")
        #expect(event.value.value(at: ["code"])?.stringValue == "dictation.person_only")
    }

    /// macOS Dictation starts inside cmux's composer: allowed from direct clicks and native
    /// context-menu picks (`userGesture` or a pane gesture), refused without any gesture.
    @Test func theHandoffAllowsDirectClickAndContextMenuPick() async {
        let calls = Calls()
        let model = AgentPaneModel(host: NoHost())
        model.dictationHandoff = handoff(calls: calls)
        model.composer = setting(.macos)

        let refused = await model.respond(to: .dictationHandoff, userGesture: false)
        #expect(refused["ok"] as? Bool != true)
        #expect(calls.system == 0)

        // PageRouter native context-menu pick passes `userGesture: true`.
        let fromMenu = await model.respond(to: .dictationHandoff, userGesture: true)
        #expect(fromMenu["ok"] as? Bool == true)
        #expect(calls.system == 1)

        // Legacy WKWebView records a pane gesture via AgentPanePersonInput.record.
        model.transport.gestures.record()
        let fromLegacy = await model.respond(to: .dictationHandoff, userGesture: false)
        #expect(fromLegacy["ok"] as? Bool == true)
        #expect(calls.system == 2)

        // Gesture is spent once.
        let spent = await model.respond(to: .dictationHandoff, userGesture: false)
        #expect(spent["ok"] as? Bool != true)
        #expect(calls.system == 2)
    }

    /// Selecting "Dictate with macOS Dictation" in the mic right-click menu sends
    /// `pane.setDictationSource` and immediately `dictation.handoff`. `composer.dictationSource`
    /// must update right away so the hand-off does not race the async settings reload.
    @Test func pickingMacOSFromMenuStartsDictationImmediately() async {
        let calls = Calls()
        let model = AgentPaneModel(host: NoHost())
        model.dictationHandoff = handoff(calls: calls)
        model.composer = setting(.cmux)
        model.onDisplaySetting = { _, _ in }

        let setReply = await model.respond(
            to: .displaySetting(path: AgentPaneComposerSetting.dictationSourcePath, value: .string("macos")),
            userGesture: true,
        )
        #expect(setReply["ok"] as? Bool == true)

        let handoffReply = await model.respond(to: .dictationHandoff, userGesture: true)
        #expect(handoffReply["ok"] as? Bool == true)
        #expect(calls.system == 1)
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
}
