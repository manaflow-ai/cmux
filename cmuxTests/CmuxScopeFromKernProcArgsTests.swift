import Foundation
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// The census reads a process's cmux scope from its raw `KERN_PROCARGS2` bytes
/// while decoding only `CMUX_*` entries. It must give the same answer as
/// decoding the whole argv and environment first.
@Suite(.serialized)
struct CmuxScopeFromKernProcArgsTests {
    private static let workspace = "11111111-1111-1111-1111-111111111111"
    private static let tab = "22222222-2222-2222-2222-222222222222"
    private static let surface = "33333333-3333-3333-3333-333333333333"

    static let cases: [(String, [UInt8])] = [
        ("no cmux entries", blob(["/bin/zsh", "-l"], ["HOME=/Users/a", "PATH=/usr/bin"])),
        ("workspace and surface", blob(["claude"], ["CMUX_WORKSPACE_ID=\(workspace)", "CMUX_SURFACE_ID=\(surface)"])),
        ("tab and panel aliases", blob(["codex"], ["CMUX_TAB_ID=\(tab)", "CMUX_PANEL_ID=\(surface)"])),
        ("later duplicate wins", blob(["node"], ["CMUX_WORKSPACE_ID=\(workspace)", "CMUX_WORKSPACE_ID=\(tab)"])),
        ("later invalid duplicate is skipped", blob([Array("node".utf8)], [Array("CMUX_WORKSPACE_ID=\(workspace)".utf8), Array("CMUX_WORKSPACE_ID=".utf8) + [0xff, 0xfe]])),
        ("invalid uuid", blob(["node"], ["CMUX_WORKSPACE_ID=not-a-uuid", "CMUX_SURFACE_ID=\(surface)"])),
        ("key without equals", blob(["node"], ["CMUX_WORKSPACE_ID", "CMUX_SURFACE_ID=\(surface)"])),
        ("combining mark after equals", blob(["node"], ["CMUX_WORKSPACE_ID=\u{301}\(workspace)"])),
        ("lowercase key is not cmux", blob(["node"], ["cmux_workspace_id=\(workspace)"])),
        ("kelvin sign in the key", blob(["node"], ["CMUX_WOR\u{212A}SPACE_ID=\(workspace)"])),
        ("kelvin key after a plain one", blob(["node"], ["CMUX_WORKSPACE_ID=\(workspace)", "CMUX_WOR\u{212A}SPACE_ID=\(tab)"])),
        ("byte order mark before the key", blob([Array("node".utf8)], [[0xef, 0xbb, 0xbf] + Array("CMUX_SURFACE_ID=\(surface)".utf8)])),
        ("hook monitor argv", blob(["/Applications/cmux.app/Contents/Resources/bin/cmux", "hooks", "codex", "monitor", "--workspace", workspace, "--surface=\(surface)"], ["HOME=/Users/a"])),
        ("hook monitor argv, uppercase", blob(["CMUX", "Hooks", "CODEX", "monitor", "--panel", surface], [])),
        ("environment beats hook argv", blob(["cmux", "hooks", "codex", "monitor", "--workspace", workspace], ["CMUX_SURFACE_ID=\(surface)"])),
        ("invalid argv[0] shifts to cmux", blob([[0xff], Array("cmux".utf8), Array("hooks".utf8), Array("codex".utf8), Array("monitor".utf8), Array("--workspace".utf8), Array(workspace.utf8)], [])),
        ("cmux in a longer name is not the cli", blob(["cmuxd", "hooks", "codex", "monitor", "--workspace", workspace], [])),
        ("other cli", blob(["/usr/bin/env", "cmux", "hooks", "codex", "monitor", "--workspace", workspace], [])),
        ("argc zero", raw(argc: 0, [Array("/bin/x".utf8)], [])),
        ("argc past the end", raw(argc: 9, [Array("/bin/x".utf8), Array("x".utf8)], [Array("CMUX_SURFACE_ID=\(surface)".utf8)])),
        ("only the count", [1, 0, 0, 0]),
        ("empty", []),
    ]

    @Test(arguments: cases.map(\.0))
    func matchesTheFullDecode(name: String) throws {
        let bytes = try #require(Self.cases.first { $0.0 == name }).1
        #expect(CmuxTopProcessSnapshot.cmuxScope(fromKernProcArgs: bytes) == Self.fullDecodeScope(bytes))
    }

    /// The CLI check resolves a relative argv[0] against the reader's working
    /// directory, so "." names the CLI when that directory is called cmux.
    @Test func relativeExecutableResolvedAgainstACmuxWorkingDirectory() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("cmux")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
        let previous = FileManager.default.currentDirectoryPath
        #expect(FileManager.default.changeCurrentDirectoryPath(directory.path))
        defer { FileManager.default.changeCurrentDirectoryPath(previous) }

        let bytes = Self.blob([".", "hooks", "codex", "monitor", "--workspace", Self.workspace], [])
        #expect(Self.fullDecodeScope(bytes)?.attributionReason == "cmux-hook-arguments")
        #expect(CmuxTopProcessSnapshot.cmuxScope(fromKernProcArgs: bytes) == Self.fullDecodeScope(bytes))
    }

    @Test func casesCoverEveryKindOfAnswer() {
        let answers = Self.cases.map { CmuxTopProcessSnapshot.cmuxScope(fromKernProcArgs: $0.1) }
        #expect(answers.contains { $0?.attributionReason == "cmux-environment" })
        #expect(answers.contains { $0?.attributionReason == "cmux-hook-arguments" })
        #expect(answers.contains { $0 == nil })
    }

    @Test(arguments: 0..<8)
    func matchesTheFullDecodeOnGeneratedBuffers(seed: Int) {
        var generator = SplitMix64(seed: UInt64(seed))
        for iteration in 0..<500 {
            let bytes = Self.generatedBuffer(using: &generator)
            #expect(
                CmuxTopProcessSnapshot.cmuxScope(fromKernProcArgs: bytes) == Self.fullDecodeScope(bytes),
                "seed \(seed) iteration \(iteration) bytes \(bytes)"
            )
        }
    }

    private static func fullDecodeScope(_ bytes: [UInt8]) -> CmuxTopProcessScope? {
        guard let process = CmuxTopProcessSnapshot.processArgumentsAndEnvironment(fromKernProcArgs: bytes) else {
            return nil
        }
        return CmuxTopProcessSnapshot.cmuxScope(arguments: process.arguments, environment: process.environment)
    }

    private static let tokens: [[UInt8]] = [
        "cmux", "CMUX", "/opt/bin/cmux", "cmuxd", "hooks", "codex", "monitor", "--workspace", "--surface",
        "--panel", workspace, surface, "--workspace=\(tab)", "node", "",
        "CMUX_WORKSPACE_ID=\(workspace)", "CMUX_TAB_ID=\(tab)", "CMUX_SURFACE_ID=\(surface)",
        "CMUX_PANEL_ID=\(surface)", "CMUX_WORKSPACE_ID=", "CMUX_SURFACE_ID", "=CMUX", "PATH=/usr/bin",
        "CMUX_WOR\u{212A}SPACE_ID=\(tab)", "\u{212A}=x",
    ].map { Array($0.utf8) } + [[0xff], [0xc3], Array("CMUX_SURFACE_ID=".utf8) + [0xe2, 0x82], [0xef, 0xbb, 0xbf] + Array("CMUX_PANEL_ID=\(surface)".utf8)]

    private static func generatedBuffer(using generator: inout SplitMix64) -> [UInt8] {
        let pick = { (generator: inout SplitMix64) -> [UInt8] in tokens[Int(generator.next() % UInt64(tokens.count))] }
        let argumentCount = Int(generator.next() % 7)
        let arguments = (0..<argumentCount).map { _ in pick(&generator) }
        let environment = (0..<Int(generator.next() % 6)).map { _ in pick(&generator) }
        let declared = Int(generator.next() % 4) == 0 ? argumentCount + Int(generator.next() % 3) : argumentCount
        var bytes = raw(argc: Int32(declared), [Array("/exec".utf8)] + arguments, environment)
        if generator.next() % 5 == 0, !bytes.isEmpty {
            bytes.removeLast(Int(generator.next() % UInt64(bytes.count)))
        }
        return bytes
    }

    private static func blob(_ arguments: [String], _ environment: [String]) -> [UInt8] {
        blob(arguments.map { Array($0.utf8) }, environment.map { Array($0.utf8) })
    }

    private static func blob(_ arguments: [[UInt8]], _ environment: [[UInt8]]) -> [UInt8] {
        raw(argc: Int32(arguments.count), [Array("/exec".utf8)] + arguments, environment)
    }

    /// The kernel's layout: argc, the exec path, padding, argv, then the environment.
    private static func raw(argc: Int32, _ pathAndArguments: [[UInt8]], _ environment: [[UInt8]]) -> [UInt8] {
        var bytes = withUnsafeBytes(of: argc.littleEndian) { Array($0) }
        for (index, string) in pathAndArguments.enumerated() {
            bytes += string + [0]
            if index == 0 { bytes += [0, 0, 0] }
        }
        for entry in environment { bytes += entry + [0] }
        return bytes
    }
}

private struct SplitMix64 {
    var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}
