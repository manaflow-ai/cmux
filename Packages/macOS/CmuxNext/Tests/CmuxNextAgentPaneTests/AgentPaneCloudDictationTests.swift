import CmuxNextDictation
import CmuxNextSettings
import CoreGraphics
import Foundation
import Testing
@testable import CmuxNextAgentPane

@Suite
struct AgentPaneCloudDictationTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake {
            throw AgentPaneHostError.daemonStopped
        }
    }

    private nonisolated struct StubCredentialResolver: CloudDictationCredentialResolving {
        let keys: [CloudDictationProvider: String]

        func availableProviders() async -> Set<CloudDictationProvider> {
            Set(keys.keys)
        }

        func credential(for provider: CloudDictationProvider) async -> CloudDictationCredential? {
            keys[provider].map { CloudDictationCredential(provider: provider, apiKey: $0) }
        }
    }

    private actor SuspendGate {
        private var cancelled = false
        private(set) var completed = false
        private var continuation: CheckedContinuation<Void, Never>?

        func wait() async {
            if !cancelled {
                await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        if cancelled {
                            continuation.resume()
                        } else {
                            self.continuation = continuation
                        }
                    }
                } onCancel: {
                    Task { await self.markCancelled() }
                }
            }
            completed = true
        }

        private func markCancelled() {
            cancelled = true
            continuation?.resume()
            continuation = nil
        }
    }

    private final class Posted {
        var presses: [(CGKeyCode, CGEventFlags)] = []
    }

    private func handoff(installed: Set<String> = [], mayPost: Bool = true, posted: Posted) -> AgentPaneDictationHandoff {
        var handoff = AgentPaneDictationHandoff()
        handoff.installedURL = { installed.contains($0) ? URL(fileURLWithPath: "/Applications/\($0).app") : nil }
        handoff.mayPost = { mayPost }
        handoff.post = { posted.presses.append(($0, $1)); return true }
        handoff.stopOwnDictation = {}
        return handoff
    }

    private func setting(_ source: AgentPaneDictationSource, shortcut: String = "") -> AgentPaneComposerSetting {
        var setting = AgentPaneComposerSetting()
        setting.dictationSource = source
        setting.dictationShortcut = shortcut
        return setting
    }

    @Test func routingMapsChatGPTAndGeminiUnlessCustomShortcutSet() {
        #expect(AgentPaneCloudDictation.provider(for: setting(.chatgpt)) == .openAI)
        #expect(AgentPaneCloudDictation.provider(for: setting(.gemini)) == .gemini)
        #expect(AgentPaneCloudDictation.provider(for: setting(.chatgpt, shortcut: "ctrl+opt+d")) == nil)
        #expect(AgentPaneCloudDictation.provider(for: setting(.gemini, shortcut: "opt+space")) == nil)
        #expect(AgentPaneCloudDictation.provider(for: setting(.cmux)) == nil)
        #expect(AgentPaneCloudDictation.provider(for: setting(.macos)) == nil)
        #expect(AgentPaneCloudDictation.provider(for: setting(.claude)) == nil)
        #expect(AgentPaneCloudDictation.provider(for: setting(.wisprFlow)) == nil)
        #expect(AgentPaneCloudDictation.provider(for: setting(.superwhisper)) == nil)
    }

    @Test func dictationSourcesOffersCloudProvidersEvenWithoutInstalledApps() async throws {
        let posted = Posted()
        let model = AgentPaneModel(host: NoHost())
        model.dictationHandoff = handoff(installed: ["com.google.GeminiMacOS"], posted: posted)
        model.cloudDictationCredentials = StubCredentialResolver(keys: [
            .openAI: "sk-openai-direct-key-123456",
            .gemini: "AIzaSyGeminiDirectKey123456",
        ])

        let reply = await model.respond(to: .dictationSources, userGesture: false)
        #expect(reply["ok"] as? Bool == true)
        let data = try #require(reply["data"] as? [String: Any])
        let sources = try #require(data["sources"] as? [[String: Any]])
        #expect(sources.map { $0["id"] as? String } == ["chatgpt", "gemini"])
        #expect(sources.first?["bundleId"] as? String == "")
        #expect(sources.first?["direct"] as? Bool == true)
        #expect(sources.last?["bundleId"] as? String == "com.google.GeminiMacOS")
        #expect(sources.last?["direct"] as? Bool == true)
    }

    @Test func handoffRoutesOpenAIAndGeminiToInBoxCloudDictation() async {
        for (source, provider, key) in [
            (AgentPaneDictationSource.chatgpt, CloudDictationProvider.openAI, "sk-openai-direct-key-123456"),
            (AgentPaneDictationSource.gemini, CloudDictationProvider.gemini, "AIzaSyGeminiDirectKey123456"),
        ] {
            let posted = Posted()
            var commands: [AgentPaneDictationCommand] = []
            let model = AgentPaneModel(host: NoHost())
            model.dictationHandoff = handoff(installed: [], mayPost: false, posted: posted)
            model.cloudDictationCredentials = StubCredentialResolver(keys: [provider: key])
            model.composer = setting(source)
            model.onDictation = { commands.append($0) }
            model.transport.gestures.record(click: true)

            let reply = await model.respond(to: .dictationHandoff, userGesture: true)
            #expect(reply["ok"] as? Bool == true)
            #expect(commands == [.startCloud(CloudDictationCredential(provider: provider, apiKey: key))])
            #expect(posted.presses.isEmpty)
        }
    }

    @Test func customShortcutOrMissingCredentialFallsBackToDesktopHandoff() async {
        let postedWithShortcut = Posted()
        var commandsWithShortcut: [AgentPaneDictationCommand] = []
        let model1 = AgentPaneModel(host: NoHost())
        model1.dictationHandoff = handoff(installed: ["com.openai.codex"], mayPost: true, posted: postedWithShortcut)
        model1.cloudDictationCredentials = StubCredentialResolver(keys: [.openAI: "sk-openai-key-1234567890"])
        model1.composer = setting(.chatgpt, shortcut: "ctrl+opt+d")
        model1.onDictation = { commandsWithShortcut.append($0) }
        model1.transport.gestures.record(click: true)

        let reply1 = await model1.respond(to: .dictationHandoff, userGesture: true)
        #expect(reply1["ok"] as? Bool == true)
        #expect(commandsWithShortcut.isEmpty)
        #expect(postedWithShortcut.presses.count == 1)

        let postedNoKey = Posted()
        var commandsNoKey: [AgentPaneDictationCommand] = []
        let model2 = AgentPaneModel(host: NoHost())
        model2.dictationHandoff = handoff(installed: ["com.openai.codex"], mayPost: true, posted: postedNoKey)
        model2.cloudDictationCredentials = StubCredentialResolver(keys: [:])
        model2.composer = setting(.chatgpt)
        model2.onDictation = { commandsNoKey.append($0) }
        model2.transport.gestures.record(click: true)

        let reply2 = await model2.respond(to: .dictationHandoff, userGesture: true)
        #expect(reply2["ok"] as? Bool == true)
        #expect(commandsNoKey.isEmpty)
        #expect(postedNoKey.presses.count == 1)

        let postedMissing = Posted()
        let model3 = AgentPaneModel(host: NoHost())
        model3.dictationHandoff = handoff(installed: [], mayPost: true, posted: postedMissing)
        model3.cloudDictationCredentials = StubCredentialResolver(keys: [:])
        model3.composer = setting(.gemini)
        model3.onDictation = { _ in }
        model3.transport.gestures.record(click: true)

        let reply3 = await model3.respond(to: .dictationHandoff, userGesture: true)
        #expect(reply3["ok"] as? Bool == false)
        #expect((reply3["error"] as? [String: Any])?["code"] as? String == "dictation.app_not_installed")
    }

    @Test func cloudFailureKindsSurfaceDistinctActionableMessages() {
        let generic = AgentPaneDictation.failureMessage(.transcriptionFailed("err"))
        let kinds: [CloudDictationFailureKind] = [
            .invalidAPIKey, .rateLimited, .audioTooLong, .timedOut, .contentBlocked, .requestFailed,
        ]
        let messages = kinds.map { AgentPaneDictation.failureMessage(.cloudTranscriptionFailed($0, "detail")) }
        #expect(Set(messages).count == kinds.count)
        #expect(messages.allSatisfy { $0 != generic && !$0.isEmpty })
    }

    @Test func closeCancelsPendingCloudResolutionAndReleasesResources() async throws {
        final class Flag { var hit = false }
        let gate = SuspendGate()
        let pane = AgentPaneDictation(send: { _ in }, microphone: DictationMicrophone())
        let flag = Flag()
        pane.resolveAndStartCloud(
            resolve: {
                await gate.wait()
                return CloudDictationCredential(provider: .openAI, apiKey: "sk-never-delivered-12345")
            },
            onCredential: { _, _ in flag.hit = true },
            onFallback: { flag.hit = true }
        )
        #expect(pane.holdsResources)
        #expect(pane.isResolvingCloud)
        pane.close()
        for _ in 0..<200 {
            if await gate.completed { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await gate.completed)
        #expect(!pane.holdsResources)
        #expect(!pane.isResolvingCloud)
        #expect(!flag.hit)
    }
}
