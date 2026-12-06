import CmuxNextBrowser
import CmuxNextBrowserAutomation
@testable import CmuxNextBrowserHost
import Darwin
import Foundation
import Observation
import Testing

/// Lawrence, 2026-12-04: "https://appstoreconnect.apple.com wants to open" waited on his screen while the agent
/// that drove the Chromium tab could neither see nor answer it (87a9da0dfc99 kept the external-app prompt the
/// person's; a Chromium tab's prompts never reached an agent at all). Every prompt kind of a tab an agent drives
/// now goes to the host as `prompt.opened`, is held off the person's screen while the agent's lease drives the
/// tab, and is answered by the host's `prompt.respond`.
@MainActor @Suite(.timeLimit(.minutes(1))) struct BrowserHostProviderPromptTests {
    /// One prompt of each kind the provider reports, with the `kind` the host reads.
    static let reported: [(BrowserPromptKind, String)] = [
        (.beforeUnload(isReload: false), "beforeUnload"),
        (.permission(.camera), "permission"), (.permission(.microphone), "permission"),
        (.permission(.cameraAndMicrophone), "permission"), (.permission(.screenShare), "permission"),
        (.permission(.automaticDownloads), "permission"), (.permission(.location), "permission"),
        (.permission(.clipboard), "permission"), (.permission(.notifications), "permission"),
        (.credentials(host: "a.test", realm: nil), "credentials"),
        (.openExternalApp(app: "Transporter", scheme: "itms-apps"), "openExternalApp"),
        (.noAppForScheme(scheme: "zoommtg"), "noAppForScheme"),
        (.systemCaptureOff(.camera), "systemCaptureOff"),
        (.screenShareSources(helper: "cmux Remote", sources: [], justGranted: false), "screenShareSources"),
        (.helperCaptureOff(helper: "cmux Remote", stage: .notRunning), "helperCaptureOff"),
        (.helperLocationOff(helper: "cmux Remote", reason: .notRunning), "helperLocationOff"),
        (.savePassword(username: "lawrence", update: false), "savePassword"),
    ]

    @Test func everyKindCrossesWithItsFieldsAndNoSecret() {
        for (kind, name) in Self.reported {
            guard case .object(let fields)? = ProviderPromptWire.wire(kind, engine: .webkit) else {
                Issue.record("\(kind) is not reported")
                continue
            }
            #expect(fields["kind"] == .string(name), "\(kind)")
            #expect(!"\(fields)".contains("lawrence"), "a saved password's user name crossed: \(fields)")
        }
        // The engines' own dialog routes report these: never twice.
        for kind: BrowserPromptKind in [.alert(message: "m"), .confirm(message: "m"), .textInput(message: "m", defaultText: nil)] {
            #expect(ProviderPromptWire.wire(kind, engine: .webkit) == nil)
            #expect(ProviderPromptWire.wire(kind, engine: .cef) == nil)
        }
        #expect(ProviderPromptWire.wire(.beforeUnload(isReload: true), engine: .cef) == nil)
        // A popup window is no tab: no engine route tells the agent of its JavaScript dialogs, so they cross.
        #expect(ProviderPromptWire.wire(.alert(message: "m"), engine: .cef, popup: true)
            == .object(["kind": .string("alert"), "message": .string("m")]))
        #expect(ProviderPromptWire.wire(.confirm(message: "m"), engine: .webkit, popup: true)
            == .object(["kind": .string("confirm"), "message": .string("m")]))
        #expect(ProviderPromptWire.wire(.textInput(message: "m", defaultText: "d"), engine: .cef, popup: true)
            == .object(["kind": .string("textInput"), "message": .string("m"), "defaultText": .string("d")]))
        #expect(ProviderPromptWire.wire(.beforeUnload(isReload: false), engine: .cef, popup: true)
            == .object(["kind": .string("beforeUnload"), "isReload": .bool(false)]))
        // An agent's answer is never "always", a password or a screen.
        for kind in ["allow", "credentials", "source", "nonsense"] {
            #expect(ProviderPromptWire.response(.object(["kind": .string(kind)])) == nil, "\(kind)")
        }
        #expect(ProviderPromptWire.response(.object(["kind": .string("allowOnce")])) == .allowOnce)
        #expect(ProviderPromptWire.response(.object(["kind": .string("text"), "text": .string("x")])) == .text("x"))
    }

    @Test func aDrivenTabsPromptGoesToTheAgentNotThePersonsScreen() async throws {
        let path = "/tmp/cmux-bh-prompt-\(getpid())-\(UInt32.random(in: 0...UInt32.max)).sock"
        let host = try StandInHost(listeningAt: path)
        let sources = PromptSources(socketPath: path)
        let provider = BrowserHostProvider(identity: ProviderIdentity(providerID: "test", installID: "test-install"),
                                           credentials: sources, tabs: sources, access: sources, driver: nil,
                                           relay: sources, marking: sources)
        provider.start()
        try await host.accept()
        _ = try await host.next { if case .hello = $0 { true } else { false } }
        await host.send(.helloAck(agentBundle: "", agentBundleSHA: "sha"))

        var answered: BrowserPromptResponse?
        let prompt = BrowserPrompt(kind: .openExternalApp(app: "Transporter", scheme: "itms-apps"),
                                   origin: "https://appstoreconnect.apple.com") { answered = $0 }
        sources.pending = [prompt]
        await host.send(.lease(targetID: "c1", lease: ProviderLease(session: "s1", actor: "uid:501", origin: "mcp",
                                                                    label: "task", sinceMs: 1, state: "driving")))
        let opened = try await host.next { if case .event(let name, _) = $0 { name == "prompt.opened" } else { false } }
        guard case .event(_, .object(let fields)) = opened else { Issue.record("no prompt.opened"); return }
        #expect(fields["targetId"] == .string("c1"))
        #expect(fields["origin"] == .string("https://appstoreconnect.apple.com"))
        #expect(fields["prompt"] == .object(["kind": .string("openExternalApp"), "app": .string("Transporter"),
                                             "scheme": .string("itms-apps")]))
        // Off the person's screen while the agent drives.
        #expect(prompt.heldForAgent)
        #expect(BrowserPrompt.shown(in: sources.pending) == nil)

        await host.send(.call(id: 9, method: "prompt.respond", params: .object([
            "targetId": .string("c1"), "promptId": fields["promptId"] ?? .null,
            "response": .object(["kind": .string("allowOnce")]),
        ])))
        let reply = try await host.next { if case .result(let id, _, _) = $0 { id == 9 } else { false } }
        guard case .result(_, _, let error) = reply else { return }
        #expect(error == nil)
        #expect(answered == .allowOnce)

        // A prompt the agent leaves shows to the person once the lease ends.
        let camera = BrowserPrompt(kind: .permission(.camera), origin: "https://a.test") { _ in }
        sources.pending = [camera]
        _ = try await host.next { if case .event(let name, _) = $0 { name == "prompt.opened" } else { false } }
        #expect(camera.heldForAgent)
        await host.send(.lease(targetID: "c1", lease: nil))
        await host.send(.call(id: 10, method: "cookies.get", params: .object([:])))
        _ = try await host.next { if case .result(let id, _, _) = $0 { id == 10 } else { false } }
        #expect(!camera.heldForAgent)
        #expect(BrowserPrompt.shown(in: sources.pending) === camera)

        provider.stop()
        withExtendedLifetime(sources) {}
        await host.close()
    }

    /// A sign-in popup a driven tab opened asks something (a JavaScript alert, a link to another app): the popup is no
    /// tab an agent can drive, so the agent that drives its opener is told, and the person's popup window holds it.
    @Test func aPopupsPromptGoesToTheAgentThatDrivesItsOpener() async throws {
        let path = "/tmp/cmux-bh-popup-\(getpid())-\(UInt32.random(in: 0...UInt32.max)).sock"
        let host = try StandInHost(listeningAt: path)
        let sources = PromptSources(socketPath: path)
        let provider = BrowserHostProvider(identity: ProviderIdentity(providerID: "test", installID: "test-install"),
                                           credentials: sources, tabs: sources, access: sources, driver: nil,
                                           relay: sources, marking: sources)
        provider.start()
        try await host.accept()
        _ = try await host.next { if case .hello = $0 { true } else { false } }
        await host.send(.helloAck(agentBundle: "", agentBundleSHA: "sha"))
        await host.send(.lease(targetID: "c1", lease: ProviderLease(session: "s1", actor: "uid:501", origin: "mcp",
                                                                    label: "task", sinceMs: 1, state: "driving")))

        var answered: BrowserPromptResponse?
        let alert = BrowserPrompt(kind: .alert(message: "Signed in"), origin: "https://accounts.example.com") { answered = $0 }
        sources.popupPending = [alert]
        let opened = try await host.next { if case .event(let name, _) = $0 { name == "prompt.opened" } else { false } }
        guard case .event(_, .object(let fields)) = opened else { Issue.record("no prompt.opened"); return }
        #expect(fields["targetId"] == .string("c1"))
        #expect(fields["popup"] == .bool(true))
        #expect(fields["prompt"] == .object(["kind": .string("alert"), "message": .string("Signed in")]))
        #expect(alert.heldForAgent, "the popup's prompt stayed on the person's screen while the agent drives its opener")

        await host.send(.call(id: 11, method: "prompt.respond", params: .object([
            "targetId": .string("c1"), "promptId": fields["promptId"] ?? .null,
            "response": .object(["kind": .string("accept")]),
        ])))
        let reply = try await host.next { if case .result(let id, _, _) = $0 { id == 11 } else { false } }
        guard case .result(_, _, let error) = reply else { return }
        #expect(error == nil)
        #expect(answered == .accept)

        // The lease's end shows what the agent left, in the popup window.
        let external = BrowserPrompt(kind: .openExternalApp(app: "Zoom", scheme: "zoommtg"), origin: "https://a.test") { _ in }
        sources.popupPending = [external]
        _ = try await host.next { if case .event(let name, _) = $0 { name == "prompt.opened" } else { false } }
        #expect(external.heldForAgent)
        await host.send(.lease(targetID: "c1", lease: nil))
        await host.send(.call(id: 12, method: "cookies.get", params: .object([:])))
        _ = try await host.next { if case .result(let id, _, _) = $0 { id == 12 } else { false } }
        #expect(!external.heldForAgent)

        provider.stop()
        withExtendedLifetime(sources) {}
        await host.close()
    }
}

/// One Chromium tab `c1` whose page asks `pending`, and whose popup windows ask `popupPending` (observable, as a
/// tab's `pendingPrompts`).
@MainActor @Observable
private final class PromptSources: ProviderCredentialsSource, ProviderTabSource, ProviderAccessSource, ProviderDevToolsRelay,
    ProviderAgentMarking {
    @ObservationIgnored private let socketPath: String
    var pending: [BrowserPrompt] = []
    var popupPending: [BrowserPrompt] = []

    init(socketPath: String) { self.socketPath = socketPath }

    func providerCredentials() async -> ProviderCredentials? {
        ProviderCredentials(socketPath: socketPath, secret: ProviderSecret("test-secret"), hostPID: getpid())
    }

    var providerTabs: [ProviderTab] {
        [ProviderTab(targetID: "c1", engine: .cef, workspace: "w", profile: "p", url: "https://appstoreconnect.apple.com/",
                     title: "A", visible: true)]
    }

    func prompts(ofTab targetID: String) -> ProviderTabPrompts {
        targetID == "c1" ? ProviderTabPrompts(page: pending, popups: popupPending) : ProviderTabPrompts()
    }

    func access(forTab targetID: String) -> ProviderTabAccess {
        ProviderTabAccess(extensionHostAccess: false, userOverride: false, extensions: [])
    }

    func prepareRelay(targetID: String) async -> Bool { false }
    func startRelay(targetID: String, onMessage: @escaping (String) -> Void, onEnd: @escaping () -> Void) -> Bool { false }
    func send(targetID: String, message: String) -> CEFDevToolsRawSend { .noBrowser }
    func stopRelay(targetID: String) {}
    func agentWillDrive(targetID: String) {}
}
