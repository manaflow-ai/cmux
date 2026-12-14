import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextLayout
import CmuxNextWakeups
import Foundation
import Testing

/// The Dock sidebar's dock.json and classic Dock restoration (cmux#74660): classic's format reads the same, its
/// rules refuse the same files, NEXT falls back to classic's ~/.config/cmux/dock.json and classic's persisted
/// session Dock (`windows[*].dock`), and heights become the column's split ratios.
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
        // The command rides in the environment alongside classic's control identity keys.
        #expect(panes[1].env == [
            "CI": "0",
            DockConfig.controlIDKey: "tests",
            DockConfig.controlTitleKey: "Tests",
            DockConfig.commandKey: "pnpm test --watch",
        ])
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

    @Test func nextConfigWinsAndFallsBackToClassicConfig() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "dock-fallback-\(UUID().uuidString)", directoryHint: .isDirectory)
        let nextDir = root.appending(path: "cmux-next", directoryHint: .isDirectory)
        let classicDir = root.appending(path: ".config/cmux", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nextDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: classicDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = BuildStatePaths(
            build: BuildIdentity(bundleID: "com.cmuxterm.app.nightly.cmux-next", bundledTag: nil),
            userHome: root,
            applicationSupport: root.appending(path: "Library/Application Support", directoryHint: .isDirectory),
            caches: root.appending(path: "Library/Caches", directoryHint: .isDirectory)
        )
        let classicURL = DockConfig.classicFile(paths: paths, environment: [:])
        #expect(classicURL.path(percentEncoded: false) == classicDir.appending(path: "dock.json").path(percentEncoded: false))
        #expect(DockConfig.loadWithClassicFallback(configDirectory: nextDir, classicURL: classicURL) == .missing)

        // Classic dock.json is read when NEXT has no dock.json.
        try Data(#"{"controls":[{"id":"classic-git","command":"lazygit"}]}"#.utf8).write(to: classicURL)
        #expect(DockConfig.loadWithClassicFallback(configDirectory: nextDir, classicURL: classicURL) == .loaded(
            DockConfig(controls: [DockConfig.Control(id: "classic-git", kind: .terminal(command: "lazygit"))])
        ))

        // NEXT's own dock.json takes precedence when present.
        let nextURL = DockConfig.file(in: nextDir)
        try Data(#"{"controls":[{"id":"next-top","command":"htop"}]}"#.utf8).write(to: nextURL)
        #expect(DockConfig.loadWithClassicFallback(configDirectory: nextDir, classicURL: classicURL) == .loaded(
            DockConfig(controls: [DockConfig.Control(id: "next-top", kind: .terminal(command: "htop"))])
        ))

        // Broken NEXT dock.json reports broken rather than silently falling back.
        try Data("{".utf8).write(to: nextURL)
        guard case .broken = DockConfig.loadWithClassicFallback(configDirectory: nextDir, classicURL: classicURL) else {
            Issue.record("a broken NEXT dock.json should report broken")
            return
        }
    }

    @Test func isolatedBuildsKeepClassicDockPathsInsideImportDirectory() throws {
        let home = URL(filePath: "/Users/me", directoryHint: .isDirectory)
        let support = URL(filePath: "/Users/me/Library/Application Support", directoryHint: .isDirectory)
        let caches = URL(filePath: "/Users/me/Library/Caches", directoryHint: .isDirectory)
        let devPaths = BuildStatePaths(
            build: BuildIdentity(bundleID: "com.cmuxterm.app.debug.tag", bundledTag: "tag"),
            userHome: home,
            applicationSupport: support,
            caches: caches
        )
        let expectedImport = try #require(devPaths.classicImportDirectory).standardizedFileURL.path

        #expect(DockConfig.classicFile(paths: devPaths, environment: [:]).standardizedFileURL.path
                == "\(expectedImport)/.config/cmux/dock.json")
        #expect(ClassicDockSnapshot.sessionsDirectory(paths: devPaths, environment: [:]).standardizedFileURL.path
                == "\(expectedImport)/cmux")

        let prodPaths = BuildStatePaths(
            build: BuildIdentity(bundleID: "com.cmuxterm.app.nightly.cmux-next", bundledTag: nil),
            userHome: home,
            applicationSupport: support,
            caches: caches
        )
        let envOverride = [BuildStatePaths.classicImportDirectoryKey: "/tmp/env-classic"]
        #expect(DockConfig.classicFile(paths: prodPaths, environment: envOverride).standardizedFileURL.path
                == "/tmp/env-classic/.config/cmux/dock.json")
        #expect(ClassicDockSnapshot.sessionsDirectory(paths: prodPaths, environment: envOverride).standardizedFileURL.path
                == "/tmp/env-classic/cmux")
    }

    @Test func classicSessionDockSnapshotDecodesSplitsAndPicksNewestChannel() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "dock-session-\(UUID().uuidString)", directoryHint: .isDirectory)
        let sessions = root.appending(path: "cmux", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let older = sessions.appending(path: "session-com.cmuxterm.app.json")
        try Data("""
        {"version":1,"windows":[{"windowId":"w1","dock":{
          "layout":{"type":"pane","pane":{"panelIds":["p1"]}},
          "panels":[{"id":"p1","type":"terminal","terminal":{"workingDirectory":"/old"}}]
        }}]}
        """.utf8).write(to: older)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1000)], ofItemAtPath: older.path)

        let newer = sessions.appending(path: "session-com.cmuxterm.app.nightly.json")
        try Data("""
        {"version":1,"windows":[{"windowId":"w2","dock":{
          "layout":{"type":"split","split":{
            "orientation":"vertical","dividerPosition":0.35,
            "first":{"type":"pane","pane":{"panelIds":["p1"]}},
            "second":{"type":"pane","pane":{"panelIds":["p2"]}}
          }},
          "panels":[
            {"id":"p1","type":"terminal","terminal":{"workingDirectory":"/work/app"}},
            {"id":"p2","type":"browser","browser":{"urlString":"https://cmux.com/docs"}}
          ]
        }}]}
        """.utf8).write(to: newer)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 2000)], ofItemAtPath: newer.path)

        // Backup -previous file with a newer mtime is ignored.
        let backup = sessions.appending(path: "session-com.cmuxterm.app-previous.json")
        try Data(#"{"version":1,"windows":[]}"#.utf8).write(to: backup)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 3000)], ofItemAtPath: backup.path)

        let node = try #require(ClassicDockSnapshot.loadNewest(in: sessions, home: "/Users/me", browsers: true))
        guard case .split(let direction, let ratio, let a, let b) = node else {
            Issue.record("expected split node from classic dock snapshot, got \(node)")
            return
        }
        #expect(direction == .down)
        #expect(abs(ratio - 0.35) < 0.001)
        #expect(a == .pane([.terminal(cwd: "/work/app")]))
        #expect(b == .pane([.browser(url: "https://cmux.com/docs", engine: nil)]))

        // Without browser support, the browser half collapses cleanly to the terminal pane.
        let terminalOnly = try #require(ClassicDockSnapshot.loadNewest(in: sessions, home: "/Users/me", browsers: false))
        #expect(terminalOnly == .pane([.terminal(cwd: "/work/app")]))
    }

    @Test @MainActor func dockSidebarSeedPlanPrioritizesNextThenClassicDockJsonThenClassicSession() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "dock-seed-\(UUID().uuidString)", directoryHint: .isDirectory)
        let nextDir = root.appending(path: "next", directoryHint: .isDirectory)
        let classicDir = root.appending(path: "classic-config", directoryHint: .isDirectory)
        let classicSessions = root.appending(path: "classic-sessions", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nextDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: classicDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: classicSessions, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let classicURL = classicDir.appending(path: "dock.json")
        let work = BackgroundWork()
        var logged: [String] = []

        // 1. Nothing anywhere -> empty plan (the New Tab page's composer).
        let empty = await DockSidebarSeed.plan(configDirectory: nextDir, classicConfigURL: classicURL,
                                               classicSessionsDirectory: classicSessions, home: "/Users/me",
                                               browsers: true, work: work, log: { logged.append($0) })
        #expect(empty.panes.isEmpty && empty.classicLayout == nil && !empty.broken && !empty.needsFill)
        #expect(empty.opensEmptyPage)
        #expect(DockSidebarSeed.firstTerminal(empty) == nil)

        // 2. Classic session snapshot dock -> restored when no dock.json exists.
        try Data("""
        {"version":1,"windows":[{"windowId":"w1","dock":{
          "layout":{"type":"pane","pane":{"panelIds":["p1","p2"]}},
          "panels":[
            {"id":"p1","type":"terminal","terminal":{"workingDirectory":"/work/classic"}},
            {"id":"p2","type":"browser","browser":{"urlString":"http://localhost:3000"}}
          ]
        }}]}
        """.utf8).write(to: classicSessions.appending(path: "session-com.cmuxterm.app.json"))
        let fromSession = await DockSidebarSeed.plan(configDirectory: nextDir, classicConfigURL: classicURL,
                                                     classicSessionsDirectory: classicSessions, home: "/Users/me",
                                                     browsers: true, work: work, log: { logged.append($0) })
        #expect(fromSession.panes.isEmpty)
        #expect(fromSession.classicLayout == .pane([.terminal(cwd: "/work/classic"), .browser(url: "http://localhost:3000", engine: nil)]))
        #expect(fromSession.needsFill)
        #expect(!fromSession.opensEmptyPage)
        #expect(DockSidebarSeed.firstTerminal(fromSession)?.directory == "/work/classic")
        #expect(DockSidebarSeed.firstTerminal(fromSession)?.command == nil)

        // 3. Classic dock.json takes precedence over classic session snapshot.
        try Data(#"{"controls":[{"id":"git","command":"lazygit","cwd":"/work/repo"}]}"#.utf8).write(to: classicURL)
        let fromClassicConfig = await DockSidebarSeed.plan(configDirectory: nextDir, classicConfigURL: classicURL,
                                                           classicSessionsDirectory: classicSessions, home: "/Users/me",
                                                           browsers: true, work: work, log: { logged.append($0) })
        #expect(fromClassicConfig.classicLayout == nil)
        #expect(fromClassicConfig.panes.count == 1)
        #expect(!fromClassicConfig.opensEmptyPage)
        #expect(DockSidebarSeed.firstTerminal(fromClassicConfig)?.directory == "/work/repo")
        #expect(DockSidebarSeed.firstTerminal(fromClassicConfig)?.command == DockConfig.startupCommand)

        // 4. NEXT dock.json takes precedence over classic dock.json.
        try Data(#"{"controls":[{"id":"next","command":"btop","cwd":"/work/next"}]}"#.utf8).write(to: DockConfig.file(in: nextDir))
        let fromNextConfig = await DockSidebarSeed.plan(configDirectory: nextDir, classicConfigURL: classicURL,
                                                        classicSessionsDirectory: classicSessions, home: "/Users/me",
                                                        browsers: true, work: work, log: { logged.append($0) })
        #expect(fromNextConfig.panes.count == 1)
        #expect(DockSidebarSeed.firstTerminal(fromNextConfig)?.directory == "/work/next")
        #expect(logged.isEmpty)
    }

    /// cmux#83826: Cmd-Opt-B opened a right dock holding an example.org page because classic's saved session
    /// (`windows[*].dock`) had one; the default is the empty Dock page (New Chat, New Terminal). Classic's session
    /// Dock comes in once, through Classic import, never as the seed of every new right dock.
    @Test @MainActor func aClassicSessionDockNeverSeedsTheRightDock() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "dock-83826-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = BuildStatePaths(
            build: BuildIdentity(bundleID: "com.cmuxterm.app.debug.dock83826", bundledTag: "dock83826"),
            userHome: root.appending(path: "home", directoryHint: .isDirectory),
            applicationSupport: root.appending(path: "support", directoryHint: .isDirectory),
            caches: root.appending(path: "caches", directoryHint: .isDirectory)
        )
        let sessions = paths.classicSessionsDirectory()
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try Data("""
        {"version":1,"windows":[{"windowId":"w1","dock":{
          "layout":{"type":"pane","pane":{"panelIds":["p1"]}},
          "panels":[{"id":"p1","type":"browser","title":"Example Domain","browser":{"urlString":"https://example.org/"}}]
        }}]}
        """.utf8).write(to: sessions.appending(path: "session-com.cmuxterm.app.json"))
        let work = BackgroundWork()
        try #require(await ClassicDockSnapshot.hasSavedSession(in: sessions, work: work), "the classic session is not where the seed looks")

        var logged: [String] = []
        let plan = await DockSidebarSeed.plan(paths: paths, home: "/Users/me", browsers: true, work: work, log: { logged.append($0) })
        #expect(plan.opensEmptyPage, "a classic session Dock seeded the right dock: \(plan)")
        #expect(plan.panes.isEmpty && !plan.needsFill && !plan.broken)
        #expect(DockSidebarSeed.firstTerminal(plan) == nil)
        #expect(logged.isEmpty)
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
