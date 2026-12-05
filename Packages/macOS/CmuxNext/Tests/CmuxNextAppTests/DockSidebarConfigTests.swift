import CmuxNextDaemonService
import CmuxNextLayout
import Foundation
import Testing

/// The Dock sidebar's dock.json (cmux#74660): classic's format reads the same, its rules refuse the same files, the
/// panes land in the right folders with their commands, and the heights become the column's split ratios.
struct DockSidebarConfigTests {
    private static func decode(_ text: String) throws(DockConfig.Failure) -> DockConfig {
        try DockConfig.decode(Data(text.utf8))
    }

    @Test func classicsDocsExampleReadsTheSame() throws {
        let config = try Self.decode("""
        {"controls":[
          {"id":"git","title":"Git","command":"lazygit","cwd":".","height":300},
          {"id":"tests","title":"Tests","command":"pnpm test --watch","cwd":"code/app","height":260,"env":{"CI":"0"}},
          {"id":"logs","title":"Logs","command":"tail -f ./logs/development.log"},
          {"id":"docs","title":"Docs","type":"browser","url":"http://127.0.0.1:8877/sidebar","chrome":false}
        ]}
        """)
        #expect(config.controls.map(\.id) == ["git", "tests", "logs", "docs"])
        #expect(config.controls[0] == DockConfig.Control(id: "git", title: "Git", kind: .terminal(command: "lazygit"), cwd: ".", height: 300))
        #expect(config.controls[1].env == ["CI": "0"])
        #expect(config.controls[3].kind == .browser(url: "http://127.0.0.1:8877/sidebar"))

        let panes = config.panes(home: "/Users/me")
        #expect(panes.map(\.directory) == ["/Users/me", "/Users/me/code/app", "/Users/me", "/Users/me"])
        // The command rides in the environment, never quoted into the shell line.
        #expect(panes[1].env == ["CI": "0", DockConfig.commandKey: "pnpm test --watch"])
        #expect(panes[3].env.isEmpty)
        // No height: the mean of the given ones.
        #expect(panes.map(\.weight) == [300, 260, 280, 280])
    }

    @Test func aTitleDefaultsToTheIDAndTypeIsCaseInsensitive() throws {
        let config = try Self.decode(#"{"controls":[{"id":" top ","command":"htop"},{"id":"web","type":"Browser","url":"https://cmux.com"}]}"#)
        #expect(config.controls[0].title == "top")
        #expect(config.controls[1].kind == .browser(url: "https://cmux.com"))
    }

    @Test func aChiefControlIsLeftOut() throws {
        let config = try Self.decode(#"{"controls":[{"id":"chief","type":"chief"},{"id":"git","command":"lazygit"}]}"#)
        #expect(config.controls.map(\.id) == ["git"])
    }

    @Test(arguments: [
        "[]",
        #"{"controls":{}}"#,
        #"{"controls":[{"id":"","command":"x"}]}"#,
        #"{"controls":[{"id":"a","command":"x"},{"id":"a","command":"y"}]}"#,
        #"{"controls":[{"id":"a"}]}"#,
        #"{"controls":[{"id":"a","command":"  "}]}"#,
        #"{"controls":[{"id":"a","type":"browser"}]}"#,
        #"{"controls":[{"id":"a","type":"pane","command":"x"}]}"#,
        #"{"controls":[{"id":"a","command":"x","env":{"N":1}}]}"#,
        "{",
    ])
    func classicsRulesRefuseTheSameFiles(_ text: String) {
        #expect(throws: DockConfig.Failure.self) { try Self.decode(text) }
    }

    @Test func foldersResolveLikeClassicsGlobalDock() {
        #expect(DockConfig.directory(nil, home: "/h") == "/h")
        #expect(DockConfig.directory("/abs", home: "/h") == "/abs")
        #expect(DockConfig.directory("~", home: "/h") == "/h")
        #expect(DockConfig.directory("~/src", home: "/h") == "/h/src")
        #expect(DockConfig.directory("src/app", home: "/h") == "/h/src/app")
    }

    @Test func heightsBecomeTopDownSplitRatios() {
        #expect(DockConfig.ratios([1]).isEmpty)
        #expect(DockConfig.ratios([1, 1]) == [0.5])
        #expect(DockConfig.ratios([1, 1, 1, 1]) == [0.25, 1.0 / 3.0, 0.5])
        #expect(DockConfig.ratios([300, 100]) == [0.75])
    }

    @Test func aMissingFileIsNotAnError() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "dock-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = DockConfig.file(in: folder)
        #expect(file.lastPathComponent == "dock.json")
        #expect(DockConfig.load(file) == .missing)
        try Data("{".utf8).write(to: file)
        guard case .broken = DockConfig.load(file) else { Issue.record("a broken file reads as broken"); return }
        try Data(#"{"controls":[{"id":"git","command":"lazygit"}]}"#.utf8).write(to: file)
        #expect(DockConfig.load(file) == .loaded(DockConfig(controls: [DockConfig.Control(id: "git", kind: .terminal(command: "lazygit"))])))
    }

    /// The line a seeded terminal's shell runs: the control's command from the environment, then the person's
    /// login shell (here `echo`, which prints the `-l` it gets).
    @Test func theStartupLineRunsTheCommandThenALoginShell() throws {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", DockConfig.startupCommand]
        process.environment = ["SHELL": "/bin/echo", DockConfig.commandKey: "printf 'ran %s' \"two words\"", "PATH": "/usr/bin:/bin"]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        process.waitUntilExit()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(text == "ran two words\n-l\n")
        #expect(process.terminationStatus == 0)
    }
}
