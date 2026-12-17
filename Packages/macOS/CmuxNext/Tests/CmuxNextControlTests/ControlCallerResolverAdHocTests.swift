@testable import CmuxNextControl
import Darwin
import Testing

/// A build signed ad hoc (every tagged DEV build): its bundled binaries keep the identifiers the linker gave them
/// (`cmux_tui-93adc3ed60a2b205`, `cmux_holder-ee19c18496b3c648`), not the file names a release build signs them by.
/// The bundled CLI still acts for whoever ran it, and a command typed in a cmux terminal (whose shell runs under
/// `/usr/bin/login`) is the terminal's shell, inside cmux. Before this, the CLI of an ad hoc build counted as cmux's
/// own code, so a request through it passed the gate unasked.
@Suite struct ControlCallerResolverAdHocTests {
    static let cli = "/Users/p/cmux DEV t.app/Contents/Resources/bin/cmux"
    static let holder = "/Users/p/Library/Application Support/cmux-tui/host-exe/1/cmux-holder"

    static func adHoc(_ identifier: String, _ cdhash: String, _ path: String) -> ControlCodeSignature {
        ControlCodeSignature(identifier: identifier, teamID: nil, cdhash: cdhash, path: path)
    }

    static func apple(_ identifier: String, _ path: String) -> ControlCodeSignature {
        ControlCodeSignature(identifier: identifier, teamID: nil, isApple: true, cdhash: "a" + identifier, path: path)
    }

    static let cliSignature = adHoc("cmux_tui-93adc3ed60a2b205", "cli", cli)

    /// pid: parent, executable, signature, arguments. The chain a fleet Mac's DEV build showed: CLI, sh (a script),
    /// zsh, login, the terminal host.
    static let tree: [pid_t: (pid_t, String, ControlCodeSignature, [String])] = [
        100: (1, "/Users/p/cmux DEV t.app/Contents/MacOS/cmux", adHoc("cmux", "app", "app"), []),
        900: (1, holder, adHoc("cmux_holder-ee19c18496b3c648", "holder", holder), []),
        901: (900, "/usr/bin/login", apple("com.apple.login", "/usr/bin/login"), ["login", "-pfl", "p", "/bin/zsh"]),
        902: (901, "/bin/zsh", apple("com.apple.zsh", "/bin/zsh"), ["-zsh"]),
        903: (902, "/bin/bash", apple("com.apple.bash", "/bin/bash"), ["sh", "/Users/p/check.sh"]),
        904: (903, cli, cliSignature, [cli, "app", "call", "auth.token"]),
        // The terminal's own command is the CLI, through login only.
        905: (901, cli, cliSignature, [cli]),
        // An outside script that runs the DEV build's CLI.
        300: (1, "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal", apple("com.apple.Terminal", "Terminal"), []),
        301: (300, "/usr/bin/python3", apple("com.apple.python3", "/usr/bin/python3"), ["python3", "/Users/p/sync.py"]),
        302: (301, cli, cliSignature, [cli]),
    ]

    static func resolver() -> ControlCallerResolver {
        ControlCallerResolver(
            lookup: { pid in tree[pid].map { ControlCallerResolver.Process(parent: $0.0, executable: $0.1) } },
            signatures: ControlCodeSignatureReader(process: { pid in tree[pid].map { .success($0.2) } ?? .failure(.gone) },
                                                   auditToken: { _ in .failure(.gone) }),
            arguments: { tree[$0]?.3 ?? [] },
            ownCode: { ControlOwnCode(teamID: nil, cdhashes: ["app", "holder", "cli"]) }, app: 100, untrusted: { [] })
    }

    @Test func theLinkersIdentifiersNameCmuxsPrograms() {
        #expect(ControlOwnCode.programName("cmux_tui-93adc3ed60a2b205") == "cmux-tui")
        #expect(ControlOwnCode.programName("cmux_holder-ee19c18496b3c648") == "cmux-holder")
        #expect(ControlOwnCode.programName("cmux_tui_host-0123456789abcdef") == "cmux-tui-host")
        #expect(ControlOwnCode.programName("cmux") == "cmux")
        #expect(ControlOwnCode.programName("com.cmuxterm.app") == "com.cmuxterm.app")
        #expect(ControlOwnCode.programName("cmux-holder") == "cmux-holder")
        let own = ControlOwnCode(teamID: nil, cdhashes: ["cli", "holder"])
        #expect(own.actsForParent(Self.cliSignature, path: Self.cli))
        #expect(own.isTerminalHost(Self.adHoc("cmux_holder-ee19c18496b3c648", "holder", Self.holder), path: Self.holder))
        // The multi-call binary's file name alone says what it is.
        #expect(own.actsForParent(Self.adHoc("anything", "cli", Self.cli), path: Self.cli))
    }

    @Test func aCommandTypedInACmuxTerminalIsItsShellPastLogin() throws {
        guard case .program(let program) = Self.resolver().resolve(904) else {
            Issue.record("got \(Self.resolver().resolve(904))")
            return
        }
        #expect(program.name == "zsh")
        #expect(program.path == "/bin/zsh")
        #expect(program.insideCmux)
    }

    @Test func aCLIThatIsATerminalsOwnCommandNamesNoProgram() {
        #expect(Self.resolver().resolve(905) == .terminalCommand)
    }

    @Test func anOutsideScriptThroughTheCLIIsTheScript() throws {
        guard case .program(let program) = Self.resolver().resolve(302) else {
            Issue.record("got \(Self.resolver().resolve(302))")
            return
        }
        #expect(program.name == "python3")
        #expect(!program.insideCmux)
        #expect(program.script == "/Users/p/sync.py")
    }

    /// The gate with this resolver: the account token through the DEV build's CLI is asked, from a cmux terminal and
    /// from outside.
    @MainActor @Test func theAccountTokenThroughAnAdHocBuildsCLIIsAsked() async {
        let resolver = Self.resolver()
        for pid: pid_t in [904, 302] {
            let card = ConsentCard(.declined)
            let gate = ControlConsentGate(caller: { _ in resolver.resolve(pid) }, approvals: .init(storage: .memory())) { await card.ask($0) }
            let refusal = await gate.refusal(for: ControlConsentGateTests.token, connection: ControlConsentGateTests.socket,
                                             catalog: ControlConsentGateTests.catalog)
            #expect(refusal?.code == "consent.declined")
            #expect(card.questions.count == 1)
        }
    }
}
