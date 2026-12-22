import AppKit
@testable import CmuxNextRemoteLayerPane
import Darwin
import Testing

/// A tab shows its helper's app icon: the app the person named, or, for a helper reached by its socket, the app whose
/// code listens there (known only once it is reached). A bare executable, or a tool inside an app's other folders,
/// shows none.
@MainActor @Suite(.serialized)
struct RemoteLayerHelperIconTests {
    @Test func theAppIsTheBundleOrTheExecutableInItsMacOSFolder() {
        #expect(RemoteLayerHelperLook.app(containing: "/Applications/Viewer.app") == "/Applications/Viewer.app")
        #expect(RemoteLayerHelperLook.app(containing: "/Applications/Viewer.app/Contents/MacOS/Viewer") == "/Applications/Viewer.app")
        #expect(RemoteLayerHelperLook.app(containing: "/Users/me/Build/My Helper.app/Contents/MacOS/helper") == "/Users/me/Build/My Helper.app")
        #expect(RemoteLayerHelperLook.app(containing: "/Applications/cmux.app/Contents/Library/RemoteLayerSample/cmux-remote-layer-sample") == nil)
        #expect(RemoteLayerHelperLook.app(containing: "/Applications/Viewer.app/Contents/Helpers/tool") == nil)
        #expect(RemoteLayerHelperLook.app(containing: "/usr/local/bin/helper") == nil)
        #expect(RemoteLayerHelperLook.app(containing: "/Contents/MacOS/helper") == nil)
    }

    /// The session hands on the app of each helper it starts or reaches, and only when its code is an app.
    @Test func aStartedHelpersAppIsHandedOn() async throws {
        let launcher = RemoteLayerPaneSessionTests.StandInLauncher(app: "/Applications/Viewer.app")
        let session = RemoteLayerPaneSession(source: .attach(socket: "/tmp/viewer.sock"), launcher: launcher)
        var apps: [String] = []
        session.onApp = { apps.append($0) }
        try await RemoteLayerPaneSessionTests.until { !apps.isEmpty }
        #expect(apps == ["/Applications/Viewer.app"])
        session.close()

        // A bare executable: started (its pid is the session's), and no app handed on. Its exit is reported, so the
        // test's pid is never signalled.
        let bareLauncher = RemoteLayerPaneSessionTests.StandInLauncher(pid: 999_999)
        let bare = RemoteLayerPaneSession(source: .launch(path: "/usr/local/bin/helper", arguments: []), launcher: bareLauncher)
        var bareApps: [String] = []
        bare.onApp = { bareApps.append($0) }
        try await RemoteLayerPaneSessionTests.until { bare.pid == 999_999 }
        #expect(bareApps.isEmpty)
        bareLauncher.exit(.exited(0))
        try await RemoteLayerPaneSessionTests.until { if case .ended = bare.phase { true } else { false } }
        bare.close()
    }

    /// A tab opened on a socket has no icon until its helper is reached; then it shows the app whose code listens, and
    /// the strip is told. Finder stands in for that app: every Mac has it.
    @Test func aSocketTabShowsTheIconOfTheAppItReaches() async throws {
        let finder = "/System/Library/CoreServices/Finder.app"
        guard FileManager.default.fileExists(atPath: finder) else { return }
        let panes = RemoteLayerPanes()
        var changed: [String] = []
        panes.onTabChange = { changed.append($0) }
        panes.prepare("tab", source: .attach(socket: "/tmp/rlp-icon-\(getpid()).sock"))
        #expect(panes.icon(for: "tab") == nil)
        panes.readIcon("tab", app: finder)
        try await RemoteLayerPaneSessionTests.until { panes.icon(for: "tab") != nil }
        #expect(changed == ["tab"])
        // The same app again (the helper restarted) keeps the image the strip has.
        let shown = panes.icon(for: "tab")
        panes.readIcon("tab", app: finder)
        await Task.yield()
        #expect(panes.icon(for: "tab") === shown)
        #expect(changed == ["tab"])
        panes.close("tab")
        #expect(panes.icon(for: "tab") == nil)
    }
}
