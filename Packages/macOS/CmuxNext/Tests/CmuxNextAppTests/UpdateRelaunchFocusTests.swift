import CmuxNextTestSupport
import Foundation
@testable import CmuxNextUpdater
import Testing

/// An update never pulls the user into the app (Leo 2026-10-26: "stop opening up my next dev ...
/// I'm not looking at it right now. So stop automatically putting me in there."). An install
/// nobody clicked, in an app that is not frontmost, relaunches behind the user's app; a click, or
/// the user being in the app, keeps the activation; a stale record does nothing.
@MainActor @Suite(.serialized) struct UpdateRelaunchFocusTests {
    private static let start = Date(timeIntervalSince1970: 1_800_000_000)

    private static func defaults() -> UserDefaults {
        UserDefaults(testSuiteName: "UpdateRelaunchFocusTests.\(UUID().uuidString)")!
    }

    private static func updater(defaults: UserDefaults, front: UpdateFrontmostApp) -> UpdaterService {
        let identity = UpdateBuildIdentity(bundleIdentifier: "com.cmuxterm.app.debug.relaunch-focus", shortVersion: "1.0.0",
                                           build: "100", minimumSystemVersion: nil,
                                           infoFeedURL: "https://files-next.cmux.com/nightly-next/appcast-arm64.xml", hasPublicKey: false)
        let updater = UpdaterService(identity: identity, policy: ManagedUpdatePolicy { false }, defaults: defaults,
                                     enableSparkle: false, recordsUpdates: false, now: { Self.start })
        updater.frontmost = { front }
        return updater
    }

    private static let nightly = UpdateFrontmostApp(isThisApp: false, pid: 7045, bundleID: "com.cmuxterm.app.nightly.next")

    @Test func onlyAnAutomaticInstallInABackgroundAppStaysBehind() {
        #expect(UpdateRelaunchFocus.staysBehind(automatic: true, appIsFrontmost: false))
        #expect(!UpdateRelaunchFocus.staysBehind(automatic: true, appIsFrontmost: true))
        #expect(!UpdateRelaunchFocus.staysBehind(automatic: false, appIsFrontmost: false))
        #expect(!UpdateRelaunchFocus.staysBehind(automatic: false, appIsFrontmost: true))
    }

    @Test func aRecordAppliesOnlyToItsBuildWhileFresh() {
        let record = UpdateRelaunchFocus(targetBuild: "200", recordedAt: Self.start, frontmostPID: 1, frontmostBundleID: nil)
        #expect(record.applies(toBuild: "200", now: Self.start.addingTimeInterval(3)))
        #expect(!record.applies(toBuild: "100", now: Self.start.addingTimeInterval(3)), "the install did not happen")
        #expect(!record.applies(toBuild: "200", now: Self.start.addingTimeInterval(UpdateRelaunchFocus.maxAge + 1)), "stale")
        #expect(!record.applies(toBuild: "200", now: Self.start.addingTimeInterval(-3600)), "written in the future")
        let unnamed = UpdateRelaunchFocus(targetBuild: nil, recordedAt: Self.start, frontmostPID: nil, frontmostBundleID: nil)
        #expect(unnamed.applies(toBuild: "anything", now: Self.start.addingTimeInterval(10)))
    }

    @Test func consumeReturnsTheRecordOnceAndClearsAStaleOne() {
        let defaults = Self.defaults()
        let record = UpdateRelaunchFocus(targetBuild: "200", recordedAt: Self.start, frontmostPID: 7045, frontmostBundleID: "x")
        UpdateRelaunchFocus.write(record, defaults: defaults)
        #expect(UpdateRelaunchFocus.consume(defaults: defaults, build: "200", now: Self.start.addingTimeInterval(5)) == record)
        #expect(UpdateRelaunchFocus.consume(defaults: defaults, build: "200", now: Self.start.addingTimeInterval(5)) == nil, "used once")

        UpdateRelaunchFocus.write(record, defaults: defaults)
        #expect(UpdateRelaunchFocus.consume(defaults: defaults, build: "200", now: Self.start.addingTimeInterval(3600)) == nil)
        #expect(defaults.data(forKey: UpdateRelaunchFocus.key) == nil, "a stale record is cleared")

        defaults.set(Data("not json".utf8), forKey: UpdateRelaunchFocus.key)
        #expect(UpdateRelaunchFocus.consume(defaults: defaults, build: "200") == nil)
        #expect(defaults.data(forKey: UpdateRelaunchFocus.key) == nil)
    }

    @Test func anAutomaticInstallWhileTheUserIsInAnotherAppRelaunchesBehindIt() {
        let defaults = Self.defaults()
        let updater = Self.updater(defaults: defaults, front: Self.nightly)
        updater.automaticInstallInFlight = true
        updater.installingBuild = "200"
        updater.updaterWillRelaunchApplication()
        let record = UpdateRelaunchFocus.consume(defaults: defaults, build: "200", now: Self.start.addingTimeInterval(2))
        #expect(record == UpdateRelaunchFocus(targetBuild: "200", recordedAt: Self.start, frontmostPID: 7045,
                                              frontmostBundleID: "com.cmuxterm.app.nightly.next"))
    }

    @Test func anAutomaticInstallWhileTheUserIsInTheAppActivatesAsBefore() {
        let defaults = Self.defaults()
        let updater = Self.updater(defaults: defaults, front: UpdateFrontmostApp(isThisApp: true, pid: 1, bundleID: "self"))
        updater.automaticInstallInFlight = true
        updater.installingBuild = "200"
        updater.recordRelaunchFocus()
        #expect(defaults.data(forKey: UpdateRelaunchFocus.key) == nil)
    }

    @Test func aClickedInstallActivatesAndClearsAnOlderRecord() {
        let defaults = Self.defaults()
        UpdateRelaunchFocus.write(UpdateRelaunchFocus(targetBuild: "200", recordedAt: Self.start, frontmostPID: 1, frontmostBundleID: nil),
                                  defaults: defaults)
        let updater = Self.updater(defaults: defaults, front: Self.nightly)
        updater.automaticInstallInFlight = false
        updater.installingBuild = "200"
        updater.recordRelaunchFocus()
        #expect(defaults.data(forKey: UpdateRelaunchFocus.key) == nil, "a click relaunches to the front")
    }

    @Test func anAutomaticInstallThatStartedWhileTheUserWasInTheAppActivatesAsBefore() {
        let defaults = Self.defaults()
        let updater = Self.updater(defaults: defaults, front: Self.nightly)
        updater.automaticInstallInFlight = true
        updater.automaticInstallFrontmost = UpdateFrontmostApp(isThisApp: true, pid: 1, bundleID: "self")
        updater.installingBuild = "200"
        updater.recordRelaunchFocus()
        #expect(defaults.data(forKey: UpdateRelaunchFocus.key) == nil, "frontmost when the install started")
    }

    /// The reopen itself: an automatic install in a background app quits and reopens behind
    /// (`open -g`, so LaunchServices never activates it) and still writes the record as the
    /// safety net; a click, or the user being in the app, lets Sparkle relaunch and activate.
    @Test func anAutomaticInstallInABackgroundAppReopensBehindWithoutSparklesRelaunch() async {
        let defaults = Self.defaults()
        let updater = Self.updater(defaults: defaults, front: Self.nightly)
        updater.keptRunningBuild = .kept
        updater.automaticInstallInFlight = true
        var willQuit: (@MainActor () async -> Bool)?
        updater.relaunchBehind = { quit, _, _ in willQuit = quit }
        #expect(updater.updaterQuitsForAutomaticInstall(build: "200"))
        #expect(updater.installingBuild == "200")
        #expect(defaults.data(forKey: UpdateRelaunchFocus.key) == nil, "nothing is recorded before the helper runs")
        #expect(await willQuit?() == true)
        #expect(UpdateRelaunchFocus.consume(defaults: defaults, build: "200", now: Self.start.addingTimeInterval(2))?.frontmostPID == 7045)
    }

    /// The user came into the app while the helper looked up the installer: no quit, no record;
    /// Sparkle relaunches it (activating).
    @Test func theUserComingInDuringTheLookupLetsSparkleRelaunch() async {
        let defaults = Self.defaults()
        var front = Self.nightly
        let updater = Self.updater(defaults: defaults, front: front)
        updater.frontmost = { front }
        updater.keptRunningBuild = .kept
        updater.automaticInstallInFlight = true
        var willQuit: (@MainActor () async -> Bool)?
        updater.relaunchBehind = { quit, _, _ in willQuit = quit }
        #expect(updater.updaterQuitsForAutomaticInstall(build: "200"))
        front = UpdateFrontmostApp(isThisApp: true, pid: 1, bundleID: "self")
        #expect(await willQuit?() == false)
        #expect(defaults.data(forKey: UpdateRelaunchFocus.key) == nil)
    }

    /// The helper could not start, or the user refused the quit: the record goes and the next launch
    /// (one the user starts) is not held behind.
    @Test func aDeclinedQuitClearsTheRecord() async {
        let defaults = Self.defaults()
        let updater = Self.updater(defaults: defaults, front: Self.nightly)
        updater.keptRunningBuild = .kept
        updater.automaticInstallInFlight = true
        var hooks: (willQuit: @MainActor () async -> Bool, declined: @MainActor () -> Void)?
        updater.relaunchBehind = { quit, declined, _ in hooks = (quit, declined) }
        #expect(updater.updaterQuitsForAutomaticInstall(build: "200"))
        _ = await hooks?.willQuit()
        #expect(defaults.data(forKey: UpdateRelaunchFocus.key) != nil)
        hooks?.declined()
        #expect(defaults.data(forKey: UpdateRelaunchFocus.key) == nil)
        #expect(!updater.automaticInstallInFlight)
    }

    @Test func aClickOrTheUserInTheAppLetsSparkleRelaunch() {
        for (automatic, front) in [(false, Self.nightly), (true, UpdateFrontmostApp(isThisApp: true, pid: 1, bundleID: "self"))] {
            let updater = Self.updater(defaults: Self.defaults(), front: front)
            updater.keptRunningBuild = .kept
            updater.automaticInstallInFlight = automatic
            var reopened = 0
            updater.relaunchBehind = { _, _, _ in reopened += 1 }
            #expect(!updater.updaterQuitsForAutomaticInstall(build: "200"))
            #expect(reopened == 0)
        }
    }

    @Test func helperLooksUpTheInstallerThenWaitsForTheAppThenOpensInTheBackground() throws {
        let app = URL(fileURLWithPath: "/Applications/cmux NEXT.app")
        let label = UpdateRelaunchBehind.installerJobLabel(bundleIdentifier: "com.cmuxterm.app.next")
        #expect(label == "com.cmuxterm.app.next-sparkle-updater")
        let ownHome = RelaunchHome.openArguments(environment: ["HOME": "/Users/ci"], accountHome: "/Users/ci")
        let arguments = UpdateRelaunchBehind.arguments(app: app, installerJob: label, openOptions: ownHome)
        #expect(arguments == ["/bin/sh", "-c", UpdateRelaunchBehind.script, app.path, label, UpdateRelaunchFocus.reopenArgument])
        #expect(UpdateRelaunchBehind.script.contains(#"exec /usr/bin/open -g "$@" "$0" --args "$reopen""#))
        #expect(try Self.openArgv(arguments) == ["/usr/bin/open", "-g", app.path, "--args", UpdateRelaunchFocus.reopenArgument],
                "a launch in the account's own home gets the open argv it always had")
        #expect(UpdateRelaunchBehind.environment == ["PATH=/usr/bin:/bin:/usr/sbin:/sbin"], "open passes its environment to the new build")
    }

    /// An app in a custom home (the release rollback drill's throwaway home) comes back in it after
    /// an update: `open` gets `--env` for each home variable, passed as arguments, never script
    /// text, so a home with a space and a quote arrives whole.
    @Test func helperReopensACustomHomeInIt() throws {
        let app = URL(fileURLWithPath: "/Applications/cmux NEXT.app")
        let drill = "/private/tmp/walk home/it's \(UUID().uuidString)"
        let options = RelaunchHome.openArguments(environment: ["HOME": drill, "CFFIXED_USER_HOME": drill], accountHome: "/Users/ci")
        let arguments = UpdateRelaunchBehind.arguments(app: app, installerJob: "job", openOptions: options)
        #expect(arguments[2] == UpdateRelaunchBehind.script)
        #expect(try Self.openArgv(arguments) == ["/usr/bin/open", "-g", "--env", "HOME=\(drill)", "--env", "CFFIXED_USER_HOME=\(drill)",
                                                 app.path, "--args", UpdateRelaunchFocus.reopenArgument])
    }

    /// A click's install in a custom home reopens in front: a plain `open` (no `-g`, no reopen
    /// argument, so the new build activates as Sparkle's relaunch does) with the home's `--env`.
    @Test func helperReopensAClickInFrontInItsHome() throws {
        let app = URL(fileURLWithPath: "/Applications/cmux NEXT.app")
        let drill = "/private/tmp/drill home \(UUID().uuidString)"
        let options = RelaunchHome.openArguments(environment: ["HOME": drill], accountHome: "/Users/ci")
        let arguments = UpdateRelaunchBehind.arguments(app: app, installerJob: "job", inBackground: false, openOptions: options)
        #expect(try Self.openArgv(arguments) == ["/usr/bin/open", "--env", "HOME=\(drill)", app.path])
    }

    /// `cmux settings install-available-update` (a click's install) in an app launched in a custom
    /// home quits and reopens itself in it; in the account's own home Sparkle relaunches as before.
    @Test func aClickInACustomHomeReopensItselfInIt() async {
        for custom in [true, false] {
            let updater = Self.updater(defaults: Self.defaults(), front: Self.nightly)
            updater.keptRunningBuild = .kept
            updater.launchHomeOptions = { custom ? ["--env", "HOME=/private/tmp/drill"] : [] }
            var willQuit: (@MainActor () async -> Bool)?
            updater.reopenInFront = { quit, _ in willQuit = quit }
            #expect(updater.updaterQuitsForInstall(build: "200") == custom)
            #expect((willQuit != nil) == custom)
            if custom {
                #expect(updater.installingBuild == "200")
                #expect(await willQuit?() == true)
            }
        }
    }

    /// An automatic install the user is in the app for, in an app launched in a custom home,
    /// quits and reopens itself in front in it (Sparkle's relaunch would leave the home); in the
    /// account's own home Sparkle relaunches as before. No relaunch record: it activates.
    @Test func anAutomaticInstallInFrontInACustomHomeReopensItselfInIt() async {
        for custom in [true, false] {
            let defaults = Self.defaults()
            let updater = Self.updater(defaults: defaults, front: UpdateFrontmostApp(isThisApp: true, pid: 1, bundleID: "self"))
            updater.keptRunningBuild = .kept
            updater.automaticInstallInFlight = true
            updater.launchHomeOptions = { custom ? ["--env", "HOME=/private/tmp/drill"] : [] }
            var behind = 0
            updater.relaunchBehind = { _, _, _ in behind += 1 }
            var willQuit: (@MainActor () async -> Bool)?
            updater.reopenInFront = { quit, _ in willQuit = quit }
            #expect(updater.updaterQuitsForAutomaticInstall(build: "200") == custom)
            #expect(behind == 0, "the user is in the app: nothing reopens behind")
            #expect((willQuit != nil) == custom)
            if custom {
                #expect(updater.installingBuild == "200")
                #expect(await willQuit?() == true)
                #expect(defaults.data(forKey: UpdateRelaunchFocus.key) == nil, "a reopen in front writes no stay-behind record")
            }
        }
    }

    /// The user came into the app while an automatic install waited to reopen behind, in a custom
    /// home, but a click, a cancel or the session's end already took the install over: nothing
    /// reopens in front (the in-front reopen runs only while the install still waits to quit).
    @Test func theUserComingInAfterATakeoverReopensNothing() async {
        var front = Self.nightly
        let updater = Self.updater(defaults: Self.defaults(), front: front)
        updater.frontmost = { front }
        updater.keptRunningBuild = .kept
        updater.automaticInstallInFlight = true
        updater.launchHomeOptions = { ["--env", "HOME=/private/tmp/drill"] }
        var cameIn: (@MainActor () -> Void)?
        updater.relaunchBehind = { _, _, inFront in cameIn = inFront }
        var reopened = 0
        updater.reopenInFront = { _, _ in reopened += 1 }
        #expect(updater.updaterQuitsForAutomaticInstall(build: "200"))
        front = UpdateFrontmostApp(isThisApp: true, pid: 1, bundleID: "self")
        // No controller holds the install here, so nothing waits to quit.
        cameIn?()
        #expect(reopened == 0)
    }

    /// The installed-build relaunch (`cmux app relaunch`) passes the home to `open` too.
    @Test func installedBuildRelaunchKeepsACustomHome() throws {
        let bundle = URL(fileURLWithPath: "/Applications/cmux NEXT.app")
        let options = RelaunchHome.openArguments(environment: ["HOME": "/private/tmp/d h", "CFFIXED_USER_HOME": "/private/tmp/d h"],
                                                 accountHome: "/Users/ci")
        let arguments = InstalledBuildRelaunch.arguments(bundle: bundle, pid: 0, openOptions: options)
        let script = arguments[2].replacingOccurrences(of: "exec /usr/bin/open", with: #"exec /usr/bin/printf '%s\n' /usr/bin/open"#)
        // A pid no process holds: the helper goes straight to open.
        let argv = [arguments[0], arguments[1], script, arguments[3], "999999", arguments[5]] + arguments.dropFirst(6)
        #expect(try RelaunchHomeShell.run(argv) == ["/usr/bin/open", "--env", "HOME=/private/tmp/d h",
                                                    "--env", "CFFIXED_USER_HOME=/private/tmp/d h", bundle.path])
    }

    /// Runs the helper's steps after the installer's exit, with `printf` in place of
    /// `/usr/bin/open`; returns the argv `open` would get, one element per line.
    private static func openArgv(_ arguments: [String]) throws -> [String] {
        let wait = #"/usr/bin/caffeinate -w "$installer" || exit 1"#
        let tail = try #require(arguments[2].components(separatedBy: wait + "\n").last)
        #expect(tail != arguments[2], "the helper waits on the installer before it opens")
        let script = tail.replacingOccurrences(of: "exec /usr/bin/open", with: #"exec /usr/bin/printf '%s\n' /usr/bin/open"#)
        return try RelaunchHomeShell.run([arguments[0], arguments[1], script] + arguments.dropFirst(3))
    }

    /// The helper itself, with stand-ins. With no installer job it answers no pid (the app then
    /// stays); a refused quit ends it opening nothing; the app's end (EOF) with no installer to wait
    /// on ends it before `open` (exit 1).
    @Test func helperAnswersTheLookupAndStopsOnARefusedQuit() throws {
        let missing = "/nonexistent/cmux \(UUID().uuidString).app"
        let arguments = UpdateRelaunchBehind.arguments(app: URL(fileURLWithPath: missing), installerJob: "com.cmuxterm.test.no-such-job")
        for refused in [true, false] {
            let helper = try #require(UpdateRelaunchBehind.spawn(arguments))
            #expect(UpdateRelaunchBehind.readInstaller(helper.stdout, timeoutMilliseconds: 10_000) == nil, "no such job: no pid")
            close(helper.stdout)
            if refused {
                UpdateRelaunchBehind.refuse(helper.writeEnd)
            } else {
                close(helper.writeEnd)
            }
            var status: Int32 = 0
            var reaped: pid_t = 0
            repeat { reaped = waitpid(helper.pid, &status, 0) } while reaped == -1 && errno == EINTR
            #expect(reaped == helper.pid)
            let code = (status >> 8) & 0xff
            #expect(code == (refused ? 0 : 1), "refused=\(refused) exit=\(code)")
        }
    }

    @Test func readInstallerTakesOnePidLine() throws {
        for (written, expected) in [("4242\n", Int32(4242)), ("\n", nil), ("x\n", nil)] as [(String, Int32?)] {
            var ends: [Int32] = [-1, -1]
            try #require(pipe(&ends) == 0)
            let bytes = Array(written.utf8)
            _ = bytes.withUnsafeBufferPointer { write(ends[1], $0.baseAddress, $0.count) }
            close(ends[1])
            #expect(UpdateRelaunchBehind.readInstaller(ends[0], timeoutMilliseconds: 1_000) == expected)
            close(ends[0])
        }
    }

    /// A background reopen stays behind whatever build starts (a failed install puts the previous
    /// one back) and however long the quit took; an ordinary launch ignores a stale record.
    @Test func aBackgroundReopenStaysBehindForAnyBuildAndAge() {
        let defaults = Self.defaults()
        let record = UpdateRelaunchFocus(targetBuild: "200", recordedAt: Self.start, frontmostPID: 7045, frontmostBundleID: "x")
        UpdateRelaunchFocus.write(record, defaults: defaults)
        #expect(UpdateRelaunchFocus.consume(defaults: defaults, build: "100", now: Self.start.addingTimeInterval(600), reopenedBehind: true) == record)
        let none = UpdateRelaunchFocus.consume(defaults: defaults, build: "100", now: Self.start, reopenedBehind: true)
        #expect(none != nil && none?.frontmostPID == nil, "no record: still behind, with no app to hand back to")
        UpdateRelaunchFocus.write(record, defaults: defaults)
        #expect(UpdateRelaunchFocus.consume(defaults: defaults, build: "100", now: Self.start.addingTimeInterval(600)) == nil)
    }

    @Test func aClickedOrFrontmostUpdateWritesRelaunchFrontOnceAndClearsOnStayBehindOrAbort() {
        let defaults = Self.defaults()
        // Clicked install writes UpdateRelaunchFront (even if another app is briefly frontmost).
        let clicked = Self.updater(defaults: defaults, front: Self.nightly)
        clicked.automaticInstallInFlight = false
        clicked.installingBuild = "200"
        clicked.recordRelaunchFocus()
        #expect(defaults.data(forKey: UpdateRelaunchFocus.key) == nil)
        let consumed = UpdateRelaunchFront.consume(defaults: defaults, build: "200", now: Self.start.addingTimeInterval(5))
        #expect(consumed == UpdateRelaunchFront(targetBuild: "200", recordedAt: Self.start))
        #expect(UpdateRelaunchFront.consume(defaults: defaults, build: "200", now: Self.start.addingTimeInterval(5)) == nil, "used once")

        // Unnamed build (InstalledBuildRelaunch / cmux app relaunch) matches any relaunched build while fresh.
        let installed = Self.updater(defaults: defaults, front: UpdateFrontmostApp(isThisApp: true, pid: 1, bundleID: "self"))
        installed.automaticInstallInFlight = false
        installed.installingBuild = nil
        installed.recordRelaunchFocus()
        #expect(UpdateRelaunchFront.consume(defaults: defaults, build: "999", now: Self.start.addingTimeInterval(3)) != nil)

        // Wrong build or stale record does not match and is cleared.
        UpdateRelaunchFront.write(UpdateRelaunchFront(targetBuild: "200", recordedAt: Self.start), defaults: defaults)
        #expect(UpdateRelaunchFront.consume(defaults: defaults, build: "100", now: Self.start.addingTimeInterval(3)) == nil)
        #expect(defaults.data(forKey: UpdateRelaunchFront.key) == nil)
        UpdateRelaunchFront.write(UpdateRelaunchFront(targetBuild: "200", recordedAt: Self.start), defaults: defaults)
        #expect(UpdateRelaunchFront.consume(defaults: defaults, build: "200", now: Self.start.addingTimeInterval(UpdateRelaunchFront.maxAge + 1)) == nil)
        #expect(defaults.data(forKey: UpdateRelaunchFront.key) == nil)

        // Background automatic install clears UpdateRelaunchFront and writes UpdateRelaunchFocus.
        UpdateRelaunchFront.write(UpdateRelaunchFront(targetBuild: "200", recordedAt: Self.start), defaults: defaults)
        let bg = Self.updater(defaults: defaults, front: Self.nightly)
        bg.automaticInstallInFlight = true
        bg.installingBuild = "200"
        bg.recordRelaunchFocus()
        #expect(defaults.data(forKey: UpdateRelaunchFront.key) == nil)
        #expect(defaults.data(forKey: UpdateRelaunchFocus.key) != nil)

        // Abandoned install clears UpdateRelaunchFront and stale installingBuild.
        UpdateRelaunchFront.write(UpdateRelaunchFront(targetBuild: "200", recordedAt: Self.start), defaults: defaults)
        clicked.installingBuild = "200"
        clicked.abandonInstall()
        #expect(defaults.data(forKey: UpdateRelaunchFront.key) == nil)
        #expect(clicked.installingBuild == nil)
    }

    @Test func consumeAtLaunchRespectsNoActivateAndReopenedBehindPrecedence() {
        let defaults = Self.defaults()
        UpdateRelaunchFront.write(UpdateRelaunchFront(targetBuild: "200", recordedAt: Self.start), defaults: defaults)
        // noActivate leaves both UserDefaults records untouched.
        let skipped = UpdateRelaunchFront.consumeAtLaunch(noActivate: true, defaults: defaults, build: "200", arguments: [], now: Self.start)
        #expect(skipped.behind == nil && !skipped.toFront)
        #expect(defaults.data(forKey: UpdateRelaunchFront.key) != nil)

        // --cmux-update-reopened-behind wins over a stale UpdateRelaunchFront record.
        let behind = UpdateRelaunchFront.consumeAtLaunch(
            noActivate: false, defaults: defaults, build: "200",
            arguments: ["cmux", UpdateRelaunchFocus.reopenArgument], now: Self.start
        )
        #expect(behind.behind != nil && !behind.toFront)
        #expect(defaults.data(forKey: UpdateRelaunchFront.key) == nil)
    }

    @Test func simulateUpdateRelaunchClearsStaleInstallStateAndWritesCurrentBuildFront() {
        let defaults = Self.defaults()
        let updater = Self.updater(defaults: defaults, front: Self.nightly)
        updater.automaticInstallInFlight = true
        updater.installingBuild = "stale-999"
        var relaunched = 0
        updater.relaunchInstalledBuild = { relaunched += 1 }
        updater.simulateUpdateRelaunch()
        #expect(relaunched == 1)
        #expect(!updater.automaticInstallInFlight)
        let front = UpdateRelaunchFront.consume(defaults: defaults, build: updater.identity.build, now: Self.start.addingTimeInterval(2))
        #expect(front?.targetBuild == updater.identity.build)
    }

    /// Restart to Update on a simulation's pretend stage simulates the relaunch; a `.ready` phase set
    /// any other way (Sparkle's, a screenshot's, a test's) is a real install click, never a silent
    /// pretend relaunch (#77305 sent every such click there, and ~45 update-click tests went red).
    @Test func onlyASimulatedStageSimulatesTheRelaunchOnRestartToUpdate() {
        let updater = Self.updater(defaults: Self.defaults(), front: Self.nightly)
        var relaunched = 0
        updater.relaunchInstalledBuild = { relaunched += 1 }
        updater.preflightOverride = { nil }
        updater.installStaged = {}
        updater.debugIndicatorPhase = .ready(version: "9.9.9")
        updater.installClicked()
        #expect(relaunched == 0, "a .ready phase with no simulation took the pretend relaunch")
        #expect(updater.updateClicks == 1, "the click never reached the install flow")

        updater.debugStage(version: "9.9.9", notes: nil)
        updater.installClicked()
        #expect(relaunched == 1, "the simulation's Restart to Update did not simulate the relaunch")
        updater.debugStage(version: nil, notes: nil)
        #expect(updater.debugStagedVersion == nil)
    }
}
