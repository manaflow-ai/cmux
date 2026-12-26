@testable import CmuxNextRemoteLayerPane
import Foundation
import Testing

/// A full-window helper starts with cmux, with no click (``RemoteLayerPanes/startItself(_:)``). A restored tab waits for
/// the person because its stored route could name any program, so the click may be left out only for code that is wholly
/// the person's choice: the build they added, sealed (the user's own helpers: built on this Mac, signed ad hoc with the
/// hardened runtime). Everything else waits as before.
@MainActor @Suite(.serialized)
struct RemoteLayerWindowHelperStartTests {
    private static func panes(_ approvals: RemoteLayerHelperApprovals = .init(storage: .memory())) -> RemoteLayerPanes {
        RemoteLayerPanes(approvals: approvals)
    }

    @Test func onlyTheAddedSealedBuildStartsWithNoClick() async throws {
        let approvals = RemoteLayerHelperApprovals(storage: .memory())
        let panes = Self.panes(approvals)
        let sealed = try RemoteLayerSealedHelperTests.helper("sealed", options: ["--options", "runtime"])
        let source = RemoteLayerHelperSource.launch(path: sealed, arguments: [])
        #expect(await !panes.startsItself(source), "not added")

        await approvals.add(try RemoteLayerCode.file(sealed).get().signer, name: "sealed")
        #expect(await panes.startsItself(source), "added, sealed and unchanged")

        // The person rebuilds it: other code at the same path.
        let rebuilt = try RemoteLayerSealedHelperTests.helper("sealed", options: ["--options", "runtime"], tightens: true)
        try FileManager.default.removeItem(atPath: sealed)
        try FileManager.default.copyItem(atPath: rebuilt, toPath: sealed)
        #expect(await !panes.startsItself(source), "a changed build waits for Start, then shows in Preview")

        let plain = try RemoteLayerSealedHelperTests.helper("plain", options: [])
        await approvals.add(try RemoteLayerCode.file(plain).get().signer, name: "plain")
        #expect(await !panes.startsItself(.launch(path: plain, arguments: [])), "added, not sealed: asked about at each start")

        #expect(await !panes.startsItself(.attach(socket: "/tmp/none.sock")), "a helper on a socket is another program's to start")
        #expect(await !panes.startsItself(.launch(path: "/no/such/helper", arguments: [])))
    }

    /// The pane starts the helper it came back with, once; one that may not start offers Start, as any restored pane does.
    @Test func aRestoredPaneStartsItselfOnceOrWaits() async throws {
        let approvals = RemoteLayerHelperApprovals(storage: .memory())
        let panes = Self.panes(approvals)
        let sealed = try RemoteLayerSealedHelperTests.helper("sealed", options: ["--options", "runtime"])
        let route = try #require(RemoteLayerHelperSource.launch(path: sealed, arguments: []).route)

        // Asked before the pane's session is made, as at a relaunch.
        panes.restore(route, for: "refused")
        #expect(panes.waitsForPerson("refused"))
        panes.startItself("refused")
        let refused = panes.session(for: "refused")
        #expect(refused.phase == .starting, "no Start button while the code is read")
        try await RemoteLayerPaneSessionTests.until { refused.phase == .paused }
        #expect(refused.starts == 0)
        #expect(panes.waitsForPerson("refused"))

        await approvals.add(try RemoteLayerCode.file(sealed).get().signer, name: "sealed")
        panes.restore(route, for: "added")
        let added = panes.session(for: "added")
        #expect(added.phase == .paused, "a tab in a pane waits")
        panes.startItself("added")
        try await RemoteLayerPaneSessionTests.until { added.starts == 1 }
        #expect(!panes.waitsForPerson("added"))
        // The person quits it: it stays quit.
        _ = panes.quit(tab: "added")
        let after = added.phase
        panes.startItself("added")
        #expect(added.phase == after)
        #expect(added.starts == 1)
        panes.close("added")
        panes.close("refused")
    }

    /// A row is named as the helper is listed: an app by its bundle's name, the bundled sample by its
    /// own, any other bare executable by its file's.
    @Test func aRowIsNamedAsTheHelperIsListed() async {
        let app = URL(filePath: "/Applications/cmux.app")
        let name = { (path: String) in await RemoteLayerWindows.name(of: .launch(path: path, arguments: []), appBundle: app) }
        #expect(await name("/System/Applications/Calculator.app") == "Calculator")
        #expect(await name(RemoteLayerPanes.sample(in: app).path) == RemoteLayerStrings.sampleName)
        #expect(await name("/tmp/cmux-remote-layer-sample") == "cmux-remote-layer-sample", "only the one in this app")
    }

    /// `fullWindow` takes no pane and needs a helper, said before the person is asked anything.
    @Test func aFullWindowTakesAHelperAndNoPane() {
        let source = RemoteLayerHelperSource.launch(path: "/h", arguments: [])
        #expect(RemoteLayerControlMethods.windowRefusal(pane: nil, source) == nil)
        #expect(RemoteLayerControlMethods.windowRefusal(pane: "pane_1", source)?["code"] as? String == "invalid_params")
        #expect(RemoteLayerControlMethods.windowRefusal(pane: nil, nil)?["code"] as? String == "invalid_params")
    }
}
