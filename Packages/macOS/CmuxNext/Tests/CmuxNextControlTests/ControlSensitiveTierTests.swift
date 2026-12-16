import CmuxNextActions
@testable import CmuxNextControl
import CmuxNextSettings
import Foundation
import Testing

/// The control socket's sensitive tier (ControlSensitiveTier): which requests ask the person for the program behind
/// them, and at which level. Every method the app registers is classified, so a new one cannot skip the tier.
@MainActor
@Suite struct ControlSensitiveTierTests {
    static let catalog = RegistryControlBridge.catalog(from: ActionRegistry.standard())

    static func needs(_ method: String, _ params: [String: JSONValue] = [:]) -> [ControlSensitiveNeed] {
        ControlSensitiveTier().needs(for: ControlRequest(id: "1", method: method, params: params), catalog: catalog)
    }

    static func run(_ action: String, _ args: [String: JSONValue] = [:]) -> [ControlSensitiveNeed] {
        needs("action.run", ["action": .string(action), "args": .object(args)])
    }

    /// Asked of every program but cmux's own code, as automation never gets a person's cookies in Chrome.
    @Test(arguments: [
        ("browser.page.cookies.get", ControlSensitiveUse.browserCookies),
        ("browser.page.storage.get", .browserCookies),
        ("auth.token", .accountSignIn),
    ])
    func everyProgramAsksForCookieReadsAndTheAccountToken(_ method: String, _ use: ControlSensitiveUse) {
        #expect(Self.needs(method) == [.init(use, .allCallersExceptOwnCode)])
    }

    /// Asked of programs started outside cmux only; an agent in a cmux terminal uses them as before.
    @Test(arguments: [
        ("browser.page.eval", ControlSensitiveUse.browserPages), ("browser.page.snapshot", .browserPages),
        ("browser.page.text", .browserPages), ("browser.page.value", .browserPages),
        ("browser.page.cookies.set", .browserCookies), ("browser.page.cookies.clear", .browserCookies),
        ("browser.page.storage.set", .browserCookies), ("browser.page.storage.clear", .browserCookies),
        ("browser.page.upload", .localFiles), ("video.frames", .localFiles),
        ("auth.handoff.mint", .accountSignIn), ("vm.agent_key.create", .cloudKeys), ("device.join_line", .cloudKeys),
        ("session.transfer.pull", .terminalCommands), ("session.transfer.open", .terminalCommands),
    ])
    func outsideProgramsAskForTheRest(_ method: String, _ use: ControlSensitiveUse) {
        #expect(Self.needs(method) == [.init(use, .outsideCallers)])
    }

    @Test(arguments: [
        ("cloudDeliverSecrets", ControlSensitiveUse.secrets), ("agentPane.deliverSecrets", .secrets),
        ("palette.toggleDictation", .microphone),
    ])
    func secretsAndTheMicrophoneAreAskedOfEveryProgram(_ action: String, _ use: ControlSensitiveUse) {
        #expect(Self.run(action) == [.init(use, .allCallersExceptOwnCode)])
    }

    @Test(arguments: ["terminal.sendText", "cloudExec", "resumeCommandSet", "resumeCommandEdit", "agent.harness.add"])
    func actionsThatRunCommandsAreAskedOfOutsidePrograms(_ action: String) {
        #expect(Self.run(action) == [.init(.terminalCommands, .outsideCallers)])
    }

    @Test func aNewTabIsSensitiveOnlyWithACommandOrAnEnvironment() {
        let command = [ControlSensitiveNeed(.terminalCommands, .outsideCallers)]
        #expect(Self.run("newTab").isEmpty)
        #expect(Self.run("newTab", ["cwd": "/tmp", "name": "build"]).isEmpty)
        #expect(Self.run("newTab", ["command": ""]).isEmpty)
        #expect(Self.run("newTab", ["command": "make"]) == command)
        #expect(Self.run("newTab", ["env": ["PATH": "/tmp"]]) == command)
        // Argument names fold as the router folds them, and `arguments` is the same as `args`.
        #expect(Self.needs("action.run", ["action": "newTab", "arguments": ["COMMAND": "make"]]) == command)
        #expect(Self.run("remote.openRemote", ["host": "box"]).isEmpty)
        #expect(Self.run("remote.openRemote", ["host": "box", "cmd": "top"]) == command)
        #expect(Self.run("space.setDefaults", ["env": ["A": "1"]]) == command)
    }

    @Test func anActionNamedByItsCLINameIsTheSameAction() throws {
        let send = try #require(Self.catalog.actions.first { $0.id == "terminal.sendText" })
        #expect(!send.cliName.isEmpty)
        #expect(Self.needs("action.run", ["cli_name": .string(send.cliName)]) == [.init(.terminalCommands, .outsideCallers)])
        #expect(Self.needs("action.run", ["id": "cloudDeliverSecrets"]) == [.init(.secrets, .allCallersExceptOwnCode)])
    }

    @Test func aBatchNeedsWhatItsOpsNeedMostDemandingFirst() {
        let ops: [JSONValue] = [["action": "splitRight"], ["action": "terminal.sendText", "args": ["text": "ls\n"]],
                                ["action": "agentPane.deliverSecrets"], ["action": "terminal.sendText"]]
        #expect(Self.needs("action.batch", ["ops": .array(ops)])
            == [.init(.secrets, .allCallersExceptOwnCode), .init(.terminalCommands, .outsideCallers)])
        #expect(Self.needs("action.batch", ["ops": [["action": "splitRight"]]]).isEmpty)
    }

    @Test func aWaitIsSensitiveOnlyWithAScriptOfTheCallers() {
        #expect(Self.needs("browser.page.wait", ["selector": "#done"]).isEmpty)
        #expect(Self.needs("browser.page.wait", ["function": "() => window.done"]) == [.init(.browserPages, .outsideCallers)])
    }

    @Test func ordinaryRequestsNeedNothing() {
        for method in ["system.ping", "snapshot.get", "browser.page.navigate", "browser.page.click", "settings.get", "palette.run"] {
            #expect(Self.needs(method).isEmpty, "\(method)")
        }
        #expect(Self.run("splitRight").isEmpty)
    }

    /// A method nobody classified is asked of outside programs: a new one is never open to every program.
    @Test func anUnclassifiedMethodIsAskedOfOutsidePrograms() {
        #expect(!ControlSensitiveTier.isClassified("example.brand_new"))
        #expect(Self.needs("example.brand_new") == [.init(.unreviewed, .outsideCallers)])
        #expect(ControlSensitiveTier.isClassified("debug.anything"))
        #expect(ControlSensitiveTier.isClassified("remoteLayer.open"))
    }

    @Test func theLevelsOrderFromOutsideToEveryCaller() {
        #expect(ControlSensitiveLevel.outsideCallers < .allCallersExceptOwnCode)
        #expect(!(ControlSensitiveLevel.allCallersExceptOwnCode < .outsideCallers))
    }

    /// Every method name a source registers (`.async("name")`, `.mainActor`, `.snapshot`, `.cloudRelay`, the browser
    /// page operations) is in the tier or reviewed. Fails for a new method that skips classification: add it to
    /// ControlSensitiveTier, in the tier or in `reviewed` with the reason it needs no answer from the person.
    @Test func everyRegisteredMethodIsClassified() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { root.deleteLastPathComponent() }
        let sources = root.appendingPathComponent("Sources")
        let registered = try Self.registeredMethods(under: sources)
        #expect(registered.count > 200, "the scan found \(registered.count) methods under \(sources.path)")
        let missed = registered.filter { !ControlSensitiveTier.isClassified($0) }.sorted()
        #expect(missed.isEmpty, "classify these in ControlSensitiveTier: \(missed)")
        // The router's own methods too.
        let router = ControlRouter(identity: testIdentity(), executor: RecordingExecutor())
        let builtins = router.methodNames.filter { !ControlSensitiveTier.isClassified($0) }
        #expect(builtins.isEmpty, "classify these in ControlSensitiveTier: \(builtins)")
    }

    /// Every catalog action that takes a command, a shell command or an environment to run is in the tier.
    @Test func everyActionThatTakesACommandIsInTheTier() {
        let running: Set<String> = ["command", "cmd", "env"]
        // A cmux app's own command (an installed app's op) and a browser extension's command run inside cmux, not in
        // a shell; nothing else may take one without being in the tier.
        let notShell: Set<String> = ["app.open", "app.command.run", "browser.extension.command"]
        for action in Self.catalog.actions where !notShell.contains(action.id) {
            let names = Set(action.arguments.map { ControlRouter.foldedArgumentName($0.name) })
            guard !names.isDisjoint(with: running) else { continue }
            #expect(ControlSensitiveTier.actionNeeds[action.id] != nil, "\(action.id) takes \(names.intersection(running))")
        }
    }

    static func registeredMethods(under folder: URL) throws -> Set<String> {
        let literal = try NSRegularExpression(pattern: #"\.(?:async|mainActor|snapshot|cloudRelay)\(\s*"([A-Za-z0-9_]+(?:\.[A-Za-z0-9_]+)+)""#)
        let pageOperation = try NSRegularExpression(pattern: #"(?<![A-Za-z])(?:page|element)\(\s*"([a-z_]+)""#)
        var found: Set<String> = []
        guard let walk = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil) else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: folder.path])
        }
        for case let file as URL in walk where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            let range = NSRange(text.startIndex..., in: text)
            for match in literal.matches(in: text, range: range) {
                if let name = Range(match.range(at: 1), in: text) { found.insert(String(text[name])) }
            }
            guard file.lastPathComponent.hasPrefix("BrowserPageService") else { continue }
            for match in pageOperation.matches(in: text, range: range) {
                if let name = Range(match.range(at: 1), in: text) { found.insert("browser.page." + text[name]) }
            }
        }
        return found
    }
}
