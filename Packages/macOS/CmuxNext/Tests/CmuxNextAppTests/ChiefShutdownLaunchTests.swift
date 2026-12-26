import AppKit
import Darwin
@testable import CmuxNextApp
import CmuxNextHomeEngine
import Foundation
import Testing

/// `cmux chief shutdown` leaves `state/shutdown`: a launch starts no Chief conversation owner
/// while it is there (also on a relaunch), and a person's explicit ask (`homeDidOpen(asked: true)`)
/// starts the owner again and takes the marker away.
@MainActor @Suite(.serialized) struct ChiefShutdownLaunchTests {
    private final class Starts {
        var files: [URL?] = []
    }

    private func makeHome(_ services: AppServices, root: URL, starts: Starts) -> HomeService {
        let home = HomeService(services: services, chiefHome: ChiefHome(root: root, isolated: true))
        home.startChiefOwner = { file in starts.files.append(file) }
        return home
    }

    @Test func shutdownMarkerHoldsOwnerAcrossRelaunchUntilAnExplicitAsk() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appending(path: "chief-shutdown-launch-\(UUID().uuidString)", directoryHint: .isDirectory)
        let state = root.appending(path: "state", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = state.appending(path: "shutdown")
        try Data().write(to: marker)

        // `canStart` needs an executable to find and the agent kill switch off; without it an ask
        // never removes the marker (ChiefBrainKeeper's rule).
        let launch = ProcessInfo.processInfo.environment["ACPMUX_AGENT_LAUNCH"]
        let disabled = ProcessInfo.processInfo.environment["CMUX_AGENTS_DISABLED"]
        setenv("CMUX_NEXT_MUX_HOST", "/usr/bin/true", 1)
        unsetenv("ACPMUX_AGENT_LAUNCH")
        unsetenv("CMUX_AGENTS_DISABLED")
        defer {
            unsetenv("CMUX_NEXT_MUX_HOST")
            if let launch { setenv("ACPMUX_AGENT_LAUNCH", launch, 1) }
            if let disabled { setenv("CMUX_AGENTS_DISABLED", disabled, 1) }
        }
        #expect(HomeBrainHost.canStart(), "the ask needs a host candidate to remove the marker")

        let starts = Starts()
        // First launch: the shutdown marker keeps the owner off.
        let first = makeHome(AppServices(environment: AppEnvironment.current([:])), root: root, starts: starts)
        first.start()
        #expect(starts.files.isEmpty, "launch started the Chief owner while state/shutdown was present")
        // The owner connection coming back without a person's ask does not start it either.
        first.homeDidOpen(asked: false)
        #expect(starts.files.isEmpty)
        #expect(FileManager.default.fileExists(atPath: marker.path), "an unasked connect removed the shutdown marker")

        // Relaunch: the marker still holds.
        let second = makeHome(AppServices(environment: AppEnvironment.current([:])), root: root, starts: starts)
        second.start()
        #expect(starts.files.isEmpty, "a relaunch started the Chief owner while state/shutdown was present")

        // A person's ask (Home opened) starts the owner once and takes the marker away.
        second.homeDidOpen(asked: true)
        #expect(starts.files.count == 1, "an explicit ask did not start the Chief owner")
        #expect(!FileManager.default.fileExists(atPath: marker.path), "the ask left the shutdown marker")

        // The next launch starts the owner at once: reopening is reversible.
        let third = makeHome(AppServices(environment: AppEnvironment.current([:])), root: root, starts: starts)
        third.start()
        #expect(starts.files.count == 2, "the launch after a reopen did not start the Chief owner")
    }
}
