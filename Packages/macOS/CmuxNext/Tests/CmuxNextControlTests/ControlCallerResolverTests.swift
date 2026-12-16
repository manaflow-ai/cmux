@testable import CmuxNextControl
import Darwin
import Testing

/// The program behind a control request (ControlCallerResolver): found past cmux's CLI and shells, named by its
/// signature, inside cmux or not. cmux's code is told by its team signature, never by a path.
@Suite struct ControlCallerResolverTests {
    static let team = "CMUXTEAM"
    static let cli = "/Applications/cmux.app/Contents/Resources/bin/cmux"

    static func own(_ identifier: String, _ path: String) -> ControlCodeSignature {
        ControlCodeSignature(identifier: identifier, teamID: team, developer: "cmux", cdhash: "c" + identifier, path: path)
    }

    static func apple(_ identifier: String, _ path: String) -> ControlCodeSignature {
        ControlCodeSignature(identifier: identifier, teamID: nil, isApple: true, cdhash: "a" + identifier, path: path)
    }

    static func developer(_ identifier: String, _ team: String, _ path: String) -> ControlCodeSignature {
        ControlCodeSignature(identifier: identifier, teamID: team, developer: "Example", cdhash: "d" + identifier, path: path)
    }

    /// pid: parent, executable, signature (nil: unsigned), arguments.
    static let tree: [pid_t: (pid_t, String, ControlCodeSignature?, [String])] = [
        // The app, and a terminal host (launchd's child) with a shell, an agent and the CLIs they run.
        100: (1, "/Applications/cmux.app/Contents/MacOS/cmux", own("com.cmuxterm.app", "/Applications/cmux.app/Contents/MacOS/cmux"), []),
        200: (1, "/Users/p/Library/Application Support/cmux-tui/host-exe/1/cmux-holder", own("cmux-holder", "holder"), []),
        201: (200, "/bin/zsh", apple("com.apple.zsh", "/bin/zsh"), ["-zsh"]),
        202: (201, "/Users/p/.local/bin/claude", developer("com.anthropic.claude-code", "ANTHROPIC", "/Users/p/.local/bin/claude"), ["claude"]),
        203: (202, cli, own("cmux", cli), [cli, "auth", "token"]),
        204: (202, "/bin/zsh", apple("com.apple.zsh", "/bin/zsh"), ["/bin/zsh", "-c", "cmux auth token"]),
        205: (204, cli, own("cmux", cli), [cli]),
        206: (201, cli, own("cmux", cli), [cli]),
        207: (200, cli, own("cmux", cli), [cli]),
        // An app outside cmux: a shell in Terminal, a Python script, an unsigned tool.
        300: (1, "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal", apple("com.apple.Terminal", "Terminal"), []),
        301: (300, "/bin/zsh", apple("com.apple.zsh", "/bin/zsh"), ["-zsh"]),
        302: (301, "/usr/bin/python3", apple("com.apple.python3", "/usr/bin/python3"), ["python3", "-u", "/Users/p/sync.py"]),
        303: (302, cli, own("cmux", cli), [cli]),
        304: (301, "/Users/p/bin/tool", nil, ["tool"]),
        305: (304, cli, own("cmux", cli), [cli]),
        // The CLI or a shell left alone under launchd (it detached from what started it).
        400: (1, cli, own("cmux", cli), [cli]),
        401: (1, "/bin/sh", apple("com.apple.sh", "/bin/sh"), ["sh"]),
        402: (401, cli, own("cmux", cli), [cli]),
        // A chat's agent under cmux's agent host (the multi-call binary, launchd's child).
        500: (1, cli, own("cmux", cli), ["acpmux", "agent-host"]),
        501: (500, "/opt/homebrew/bin/codex", developer("codex", "OPENAI", "/opt/homebrew/bin/codex"), ["codex"]),
        502: (501, cli, own("cmux", cli), [cli]),
        // An outside app that starts cmux's agent host itself: what runs under it is still outside.
        600: (1, "/Applications/Other.app/Contents/MacOS/Other", developer("com.example.other", "OTHER", "Other"), []),
        601: (600, cli, own("cmux", cli), ["acpmux"]),
        602: (601, "/usr/local/bin/agent", developer("agent", "OTHER", "/usr/local/bin/agent"), ["agent"]),
        603: (602, cli, own("cmux", cli), [cli]),
        // cmux's Chief and the app's own children.
        700: (1, "/Applications/cmux.app/Contents/Resources/bin/optchat-chief", own("optchat-chief", "chief"), []),
        701: (700, cli, own("cmux", cli), [cli]),
        702: (100, cli, own("cmux", cli), [cli]),
        // A program the app started that is not cmux (an any-content pane's helper), and what it runs.
        800: (100, "/Users/p/bin/helper", developer("helper", "OTHER", "/Users/p/bin/helper"), []),
        801: (800, cli, own("cmux", cli), [cli]),
    ]

    static func resolver(untrusted: Set<pid_t> = []) -> ControlCallerResolver {
        let read: @Sendable (pid_t) -> Result<ControlCodeSignature, ControlCodeSignatureProblem> = { pid in
            guard let entry = tree[pid] else { return .failure(.gone) }
            return entry.2.map { .success($0) } ?? .failure(.unsigned)
        }
        return ControlCallerResolver(
            lookup: { pid in tree[pid].map { ControlCallerResolver.Process(parent: $0.0, executable: $0.1) } },
            signatures: ControlCodeSignatureReader(process: read, auditToken: { _ in .failure(.gone) }),
            arguments: { tree[$0]?.3 ?? [] },
            ownCode: { ControlOwnCode(teamID: team) }, app: 100, untrusted: { untrusted })
    }

    static func program(_ pid: pid_t, untrusted: Set<pid_t> = []) throws -> ControlCallerProgram {
        guard case .program(let program) = resolver(untrusted: untrusted).resolve(pid) else {
            throw ResolveFailure(pid: pid, got: resolver(untrusted: untrusted).resolve(pid))
        }
        return program
    }

    struct ResolveFailure: Error {
        let pid: pid_t
        let got: ControlRealCaller
    }

    /// The bundled CLI is never the caller: the agent that ran it is, directly or through a shell it started.
    @Test func theCLIInTheMiddleResolvesToTheAgentThatRanIt() throws {
        for pid: pid_t in [203, 205] {
            let agent = try Self.program(pid)
            #expect(agent.pid == 202)
            #expect(agent.name == "claude")
            #expect(agent.insideCmux)
            #expect(!agent.isInterpreter)
            #expect(agent.identity?.key == "ANTHROPIC.com.anthropic.claude-code")
        }
    }

    @Test func aCommandTypedAtATerminalPromptIsTheShellsInsideCmux() throws {
        let shell = try Self.program(206)
        #expect(shell.pid == 201 && shell.name == "zsh")
        #expect(shell.insideCmux && shell.isInterpreter)
        #expect(shell.identity?.key == "apple.com.apple.zsh")
        #expect(Self.resolver().resolve(207) == .terminalCommand)
    }

    @Test func aScriptOutsideCmuxIsItsInterpreterWithTheScriptNamed() throws {
        let python = try Self.program(303)
        #expect(python.pid == 302 && python.name == "python3")
        #expect(!python.insideCmux && python.isInterpreter)
        #expect(python.script == "/Users/p/sync.py")
        #expect(ControlRealCaller.program(python).label == "python3 sync.py")
    }

    @Test func anUnsignedProgramIsNamedWithNoIdentity() throws {
        let tool = try Self.program(305)
        #expect(tool.name == "tool" && !tool.insideCmux)
        #expect(tool.signature == nil && tool.signatureProblem == .unsigned)
        #expect(tool.identity == nil)
    }

    @Test func aDetachedCLIHasNoProgramToAskAbout() {
        #expect(Self.resolver().resolve(400) == .unidentified)
        #expect(Self.resolver().resolve(402) == .unidentified)
        #expect(Self.resolver().resolve(9999) == .unidentified)
    }

    @Test func anAgentUnderCmuxsAgentHostIsInside() throws {
        let codex = try Self.program(502)
        #expect(codex.pid == 501 && codex.insideCmux)
        #expect(ControlRealCaller.program(codex).label == ControlStrings.format("control.caller.fromTerminal", "%@, from a cmux terminal", "codex"))
    }

    /// An outside program does not become inside by starting cmux's own multi-call binary first.
    @Test func anOutsideAppCannotBorrowCmuxsAgentHost() throws {
        let agent = try Self.program(603)
        #expect(agent.pid == 602 && !agent.insideCmux)
    }

    @Test func cmuxsOwnCodeIsTheAppChiefAndWhatTheAppRuns() {
        #expect(Self.resolver().resolve(100) == .ownCode("com.cmuxterm.app"))
        #expect(Self.resolver().resolve(701) == .ownCode("optchat-chief"))
        #expect(Self.resolver().resolve(702) == .ownCode("com.cmuxterm.app"))
        #expect(Self.resolver().resolve(200) == .ownCode("cmux-holder"))
    }

    @Test func whatAnUntrustedHelperRunsIsOutsideThoughTheAppStartedIt() throws {
        let helper = try Self.program(801, untrusted: [800])
        #expect(helper.pid == 800 && !helper.insideCmux)
        let unflagged = try Self.program(801)
        #expect(unflagged.pid == 800 && unflagged.insideCmux)
    }

    @Test func anotherTeamsCodeNamedLikeCmuxIsNotCmux() throws {
        var resolver = Self.resolver()
        resolver.ownCode = { ControlOwnCode(teamID: "SOMEONEELSE") }
        guard case .program(let program) = resolver.resolve(203) else {
            Issue.record("the CLI of another team resolved as cmux's own code")
            return
        }
        // Under another team, `cmux` is a program like any other: the first one the walk meets.
        #expect(program.pid == 203)
    }

    /// An ad hoc build owns exactly the code in its bundle, by code hash.
    @Test func anAdHocBuildOwnsOnlyItsBundlesCode() {
        let local = ControlOwnCode(teamID: nil, cdhashes: ["ccmux"])
        #expect(local.owns(Self.own("cmux", Self.cli)))
        #expect(!local.owns(Self.developer("cmux", Self.team, Self.cli)))
        #expect(!ControlOwnCode(teamID: Self.team).owns(Self.apple("com.apple.zsh", "/bin/zsh")))
    }

    @Test func interpretersAndTheirScriptsAreRecognized() {
        for name in ["python3", "python3.12", "node", "ruby", "osascript", "bun", "Python"] {
            #expect(ControlCallerResolver.isInterpreter(name), "\(name)")
        }
        for name in ["claude", "codex", "pythonista-tool", "git"] {
            #expect(!ControlCallerResolver.isInterpreter(name), "\(name)")
        }
        #expect(ControlCallerResolver.script(in: ["node", "--inspect", "app.js"]) == "app.js")
        #expect(ControlCallerResolver.script(in: ["sh", "-c", "cmux auth token"]) == "cmux auth token")
        #expect(ControlCallerResolver.script(in: ["python3"]) == nil)
        #expect(ControlCallerResolver.appBundle(of: "/Applications/Foo.app/Contents/MacOS/foo") == "/Applications/Foo.app")
        #expect(ControlCallerResolver.appBundle(of: "/usr/bin/python3") == nil)
    }

    /// The kernel's argument list for a process, read for the script an interpreter runs: this test process's own.
    @Test func aProcesssArgumentsAreReadFromTheKernel() {
        #expect(ControlCallerResolver.processArguments(getpid()) == Array(CommandLine.arguments.prefix(16)))
        #expect(ControlCallerResolver.processArguments(-1).isEmpty)
    }

    @Test func programIdentitiesAreBySigner() throws {
        let team = try #require(ControlProgramIdentity(Self.developer("tool", "TEAM1", "/x")))
        #expect(team.key == "TEAM1.tool" && team.signer == "team TEAM1" && team.cdhash == nil)
        let apple = try #require(ControlProgramIdentity(Self.apple("com.apple.python3", "/usr/bin/python3")))
        #expect(apple.key == "apple.com.apple.python3" && apple.signer == "Apple")
        let local = try #require(ControlProgramIdentity(ControlCodeSignature(identifier: "a.out", teamID: nil, cdhash: "0123456789abcdef", path: "/x")))
        #expect(local.key == "local.a.out.0123456789ab" && local.cdhash == "0123456789abcdef")
        // Another build of an ad hoc program is another program.
        #expect(ControlProgramIdentity(ControlCodeSignature(identifier: "a.out", teamID: nil, cdhash: "ffff", path: "/x")) != local)
    }
}
