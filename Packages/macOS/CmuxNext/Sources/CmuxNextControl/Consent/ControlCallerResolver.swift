public import Darwin
import CmuxNextCompat
import Foundation

/// The program behind a control request: the process the person would name, found past cmux's own CLI and the
/// shells between it and the program that ran them. The bundled `cmux` CLI is never the caller: it acts for
/// whoever ran it (an agent, a script, the person at a terminal).
public enum ControlRealCaller: Sendable, Equatable {
    /// cmux's own code, by its signature: the terminal daemon, Chief, the device hub, the app itself.
    case ownCode(String)
    /// A program: an agent in a cmux terminal, a script, an app outside cmux.
    case program(ControlCallerProgram)
    /// A cmux command a cmux terminal runs as its own command (`cmux ...` with no shell or program between): inside
    /// cmux, but no program to ask about.
    case terminalCommand
    /// Nothing but cmux's CLI and shells up to launchd or a process cmux cannot read (a command that detached from
    /// what started it): no one to ask about.
    case unidentified
}

/// A program that asked, as the card names it.
public struct ControlCallerProgram: Sendable, Equatable {
    public var pid: pid_t
    /// Its file name, or its app's name.
    public var name: String
    /// Its executable.
    public var path: String
    /// The app bundle it runs from, for its icon; nil for a bare executable.
    public var appPath: String?
    /// Its signature; nil when it has none cmux can remember it by (``signatureProblem``).
    public var signature: ControlCodeSignature?
    public var signatureProblem: ControlCodeSignatureProblem?
    /// It was started inside this cmux: in a cmux terminal or an agent chat, by nothing from outside cmux.
    public var insideCmux: Bool
    /// It runs scripts (a shell, Python, Node): approving it approves every script it runs.
    public var isInterpreter: Bool
    /// The script it runs, or the command a shell was typed, when its arguments name one.
    public var script: String?

    public init(pid: pid_t, name: String, path: String, appPath: String? = nil, signature: ControlCodeSignature?,
                signatureProblem: ControlCodeSignatureProblem? = nil, insideCmux: Bool, isInterpreter: Bool = false,
                script: String? = nil) {
        self.pid = pid
        self.name = name
        self.path = path
        self.appPath = appPath
        self.signature = signature
        self.signatureProblem = signatureProblem
        self.insideCmux = insideCmux
        self.isInterpreter = isInterpreter
        self.script = script
    }

    /// How cmux remembers the person's answer for it; nil without a signature.
    public var identity: ControlProgramIdentity? { signature.flatMap(ControlProgramIdentity.init) }
}

/// Walks a request's process tree to its real caller (``ControlRealCaller``).
public struct ControlCallerResolver: Sendable {
    public struct Process: Sendable, Equatable {
        public var parent: pid_t
        public var executable: String?

        public init(parent: pid_t, executable: String?) {
            self.parent = parent
            self.executable = executable
        }
    }

    /// Parent and executable of a process; nil when it is gone.
    public var lookup: @Sendable (pid_t) -> Process?
    public var signatures: ControlCodeSignatureReader
    /// A process's arguments, for the script an interpreter runs.
    public var arguments: @Sendable (pid_t) -> [String]
    /// cmux's own code, read on first use (an ad hoc build hashes its bundle's executables).
    public var ownCode: @Sendable () -> ControlOwnCode
    /// This app's pid.
    public var app: pid_t
    /// Processes the app started that are not cmux (an any-content pane's helper): nothing under one is inside.
    public var untrusted: @Sendable () -> Set<pid_t>

    public init(lookup: @escaping @Sendable (pid_t) -> Process?, signatures: ControlCodeSignatureReader,
                arguments: @escaping @Sendable (pid_t) -> [String], ownCode: @escaping @Sendable () -> ControlOwnCode, app: pid_t = getpid(),
                untrusted: @escaping @Sendable () -> Set<pid_t> = { [] }) {
        self.lookup = lookup
        self.signatures = signatures
        self.arguments = arguments
        self.ownCode = ownCode
        self.app = app
        self.untrusted = untrusted
    }

    /// The system's process table and the Security framework.
    public static func system(ownCode: @escaping @Sendable () -> ControlOwnCode,
                              untrusted: @escaping @Sendable () -> Set<pid_t> = { [] }) -> ControlCallerResolver {
        ControlCallerResolver(lookup: { pid in ControlPeerAncestry.system.lookup(pid).map { Process(parent: $0.parent, executable: $0.executable) } },
                              signatures: .system, arguments: processArguments, ownCode: ownCode, untrusted: untrusted)
    }

    private enum Kind: Equatable {
        case app
        case passesToParent
        case terminalHost
        case component(String)
        case shell
        case other
    }

    private struct Link {
        let pid: pid_t
        let process: Process
        let signature: Result<ControlCodeSignature, ControlCodeSignatureProblem>
        let kind: Kind
    }

    /// The real caller behind `peer`; `token` is the peer's audit token, which names that one process.
    public func resolve(_ peer: pid_t, token: audit_token_t? = nil) -> ControlRealCaller {
        let untrusted = untrusted()
        var chain: [Link] = []
        var current = peer
        var reachedLaunchd = false
        for _ in 0..<64 {
            if current <= 1 {
                reachedLaunchd = true
                break
            }
            guard let process = lookup(current) else { break }
            let signature = chain.isEmpty ? (token.map(signatures.auditToken) ?? signatures.process(current)) : signatures.process(current)
            chain.append(Link(pid: current, process: process, signature: signature, kind: kind(current, process, signature)))
            if current == app || process.parent == current || process.parent < 0 { break }
            current = process.parent
        }
        // cmux's multi-call programs and shells up to launchd or a process gone: whatever started them detached, and
        // cmux's own daemons do not ask through the CLI.
        guard let index = chain.firstIndex(where: { $0.kind != .passesToParent && $0.kind != .shell }),
              let link = chain[checked: index] else { return .unidentified }
        if chain.prefix(through: index).contains(where: { untrusted.contains($0.pid) }) { return program(link, inside: false) }
        switch link.kind {
        case .app, .component:
            return .ownCode(name(link))
        case .terminalHost:
            // Typed in a cmux terminal with no program but shells and cmux between: the terminal's shell is the program,
            // inside (the shell nearest the host: a terminal starts it through `login`, which names no program). A
            // terminal whose own command is a cmux command has no program to name.
            guard index > 0 else { return .ownCode(name(link)) }
            let shell = chain.prefix(upTo: index).last { $0.kind == .shell && !Self.launchers.contains(Self.fileName($0.process.executable ?? "")) }
            return shell.map { program($0, inside: true) } ?? .terminalCommand
        default:
            let above = chain.dropFirst(index + 1)
            return program(link, inside: isInside(above, reachedLaunchd: reachedLaunchd, untrusted: untrusted))
        }
    }

    /// Whether the processes above a program are cmux's: the walk reaches the app or one of its components (a terminal
    /// host, Chief) with no program from outside cmux on the way, or launchd past only cmux's own daemons. cmux's
    /// multi-call programs act for their parent, so a program from outside that started one does not become inside.
    private func isInside(_ above: ArraySlice<Link>, reachedLaunchd: Bool, untrusted: Set<pid_t>) -> Bool {
        var sawOwn = false
        for link in above {
            if untrusted.contains(link.pid) { return false }
            switch link.kind {
            case .app, .terminalHost, .component: return true
            case .passesToParent: sawOwn = true
            case .shell, .other: if sawOwn { return false }
            }
        }
        return sawOwn && reachedLaunchd
    }

    private func kind(_ pid: pid_t, _ process: Process, _ signature: Result<ControlCodeSignature, ControlCodeSignatureProblem>) -> Kind {
        if pid == app { return .app }
        let own = ownCode()
        if case .success(let signed) = signature, own.owns(signed) {
            let path = process.executable ?? signed.path
            if own.actsForParent(signed, path: path) { return .passesToParent }
            if own.isTerminalHost(signed, path: path) { return .terminalHost }
            return .component(signed.identifier)
        }
        let file = Self.fileName(process.executable ?? "")
        return ControlPeerAncestry.shells.contains(file.lowercased()) ? .shell : .other
    }

    private func program(_ link: Link, inside: Bool) -> ControlRealCaller {
        let path = link.process.executable ?? ""
        let file = Self.fileName(path)
        let app = Self.appBundle(of: path)
        let interpreter = link.kind == .shell || link.kind == .passesToParent || Self.isInterpreter(file)
        let script = interpreter ? Self.script(in: arguments(link.pid)) : nil
        var signature: ControlCodeSignature?
        var problem: ControlCodeSignatureProblem?
        switch link.signature {
        case .success(let signed): signature = signed
        case .failure(let failure): problem = failure
        }
        return .program(ControlCallerProgram(pid: link.pid, name: app.flatMap(Self.appName) ?? (file.isEmpty ? "pid \(link.pid)" : file),
                                             path: path, appPath: app, signature: signature, signatureProblem: problem,
                                             insideCmux: inside, isInterpreter: interpreter, script: script))
    }

    private func name(_ link: Link) -> String {
        if case .success(let signed) = link.signature { return signed.identifier }
        return Self.fileName(link.process.executable ?? "cmux")
    }

    /// What starts a shell without being one a person types into: `login` (a cmux terminal's shell runs under it) and
    /// `env`.
    static let launchers: Set<String> = ["login", "env"]

    static func fileName(_ path: String) -> String { String(path.split(separator: "/").last ?? Substring(path)) }

    /// Programs that run scripts they are given: approving one approves every script it runs.
    static let interpreters = ["python", "node", "ruby", "perl", "osascript", "bun", "deno", "php", "lua", "tclsh", "wish",
                               "java", "pwsh", "rscript", "expect", "swift", "uv", "npx", "tsx"]

    static func isInterpreter(_ file: String) -> Bool {
        let lowered = file.lowercased()
        return interpreters.contains { lowered == $0 || lowered.hasPrefix($0 + ".") || lowered.hasPrefix($0) && lowered.dropFirst($0.count).allSatisfy { $0.isNumber || $0 == "." } }
    }

    /// The first argument after the program that is not an option: the script it runs; `-c`/`-e` give inline code.
    static func script(in arguments: [String]) -> String? {
        var rest = arguments.dropFirst()
        while let first = rest.first {
            if first == "-c" || first == "-e" { return rest.dropFirst().first.map { String($0.prefix(200)) } }
            if first.hasPrefix("-") {
                rest = rest.dropFirst()
                continue
            }
            return String(first.prefix(400))
        }
        return nil
    }

    /// The `.app` an executable runs from (`/Applications/Foo.app/Contents/MacOS/foo` is in `/Applications/Foo.app`).
    static func appBundle(of path: String) -> String? {
        guard let range = path.range(of: ".app/Contents/MacOS/", options: .backwards) else { return nil }
        return String(path.prefix(upTo: range.lowerBound)) + ".app"
    }

    static func appName(_ appPath: String) -> String? {
        guard let bundle = Bundle(path: appPath) else { return nil }
        let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") ?? bundle.object(forInfoDictionaryKey: "CFBundleName")) as? String
        return name?.isEmpty == false ? name : nil
    }
}

extension ControlCallerResolver {
    /// A process's arguments (`KERN_PROCARGS2`), for the script an interpreter runs: its argument count, its executable
    /// path, the NULs that pad it, then its arguments and its environment, each ending in a NUL.
    static func processArguments(_ pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
        let count = buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        let fields = buffer.prefix(size).dropFirst(MemoryLayout<Int32>.size)
            .split(separator: 0, maxSplits: 256, omittingEmptySubsequences: false)
        return fields.dropFirst().drop(while: \.isEmpty).prefix(max(0, min(Int(clamping: count), 16)))
            .map { String(decoding: $0, as: UTF8.self) }
    }
}
