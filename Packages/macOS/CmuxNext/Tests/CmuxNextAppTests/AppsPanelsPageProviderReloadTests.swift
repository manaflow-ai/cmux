import CmuxNextAgentPane
@testable import CmuxNextApps
import CmuxNextPages
import Foundation
import Testing
@testable import CmuxNextApp

/// What an app scene's page hears beyond its ops and status: a refused save on every surface, and
/// the host's drawings of the SF Symbols its scenes name.
@MainActor @Suite struct AppsPanelsPageProviderReloadTests {
    private static let page = PageCallContext(page: PageDescriptor.agent.id)

    /// A saved script that does not load keeps every drawn view of the app on the script before it
    /// (``AppSceneModel/reloadFailure``): each surface's page hears the refused save, a page that
    /// subscribes later hears it too, and the next good save's reset scene clears it.
    @Test func forwardsAndClearsTheRefusedSaveOnEverySurface() async throws {
        let transport = FakePanelsTransport(manifest: FakePanelsTransport.everySurface())
        let client = try await AppsPanelsPageProviderTests.listedClient(transport)
        let provider = AppsPanelsPageProvider(client: client)
        let reason = "init: SyntaxError: expecting ';' at main.js:2:12"
        let drawn: [AppSceneOp] = [.create(id: "t", type: "Text", props: ["text": "Hi"]), .root(id: "t")]
        var heard: [(mountID: String, box: ReloadHeard, subscription: PageSubscription)] = []
        for (surface, section) in [("pane", nil), ("sessionInfoSection", "cmux.session.info.section/1"),
                                   ("sidebarSection", "cmux.section/1"), ("hoverCard", nil)] as [(String, String?)] {
            let mountID = try #require(try await AppsPanelsPageProviderTests.mount(provider, surface: surface, section: section)["mount_id"]?.stringValue)
            await client.tail?.value
            let box = ReloadHeard()
            let subscription = try await provider.subscribe("cmux.apps.panels.scene", filter: .object(["mount_id": .string(mountID)]),
                                                            context: Self.page) { box.events.append($0) }
            #expect(!box.events.contains { $0["reload_failure"] != nil }, "a mount with no refused save says nothing of one")
            transport.onEvent?(.scene(mountID: mountID, ops: drawn))
            #expect(box.events.last?["status"]?.stringValue == "ready")
            heard.append((mountID, box, subscription))
        }

        transport.onEvent?(.reloadFailed(app: "local/customize", reason: reason))
        for (mountID, box, _) in heard {
            #expect(box.events.last?["mount_id"]?.stringValue == mountID)
            #expect(box.events.last?["reload_failure"]?["reason"]?.stringValue == reason)
            let count = box.events.count
            // The same refused save again sends nothing.
            transport.onEvent?(.reloadFailed(app: "local/customize", reason: reason))
            #expect(box.events.count == count)
        }

        // A page that subscribes after the refused save hears it with the status.
        let (paneID, _, _) = try #require(heard.first)
        let late = ReloadHeard()
        let lateSubscription = try await provider.subscribe("cmux.apps.panels.scene", filter: .object(["mount_id": .string(paneID)]),
                                                            context: Self.page) { late.events.append($0) }
        #expect(late.events.map { $0["status"]?.stringValue } == ["ready", nil])
        #expect(late.events.last?["reload_failure"]?["reason"]?.stringValue == reason)

        // The next good save resets the scene: the mark goes, after the scene that replaced it.
        transport.onEvent?(.scene(mountID: paneID, ops: drawn, reset: true))
        #expect(late.events.last?["reload_failure"] == .null)
        #expect(late.events.dropLast().last?["ops"] != nil)
        #expect(heard.first?.box.events.last?["reload_failure"] == .null)
        _ = (heard, lateSubscription)
    }

    @Test func servesAnySFSymbolAsATemplatePNG() async throws {
        let client = try await AppsPanelsPageProviderTests.listedClient(FakePanelsTransport(manifest: FakePanelsTransport.everySurface()))
        let provider = AppsPanelsPageProvider(client: client)
        // A page whose host does not serve the prefix gets no symbol base.
        #expect(try await AppsPanelsPageProviderTests.mount(provider, surface: "pane")["symbol_base"] == nil)
        provider.servesBundleImages = true
        let reply = try await AppsPanelsPageProviderTests.mount(provider, surface: "pane")
        let mountID = try #require(reply["mount_id"]?.stringValue)
        #expect(reply["symbol_base"]?.stringValue == "/__appsymbol/")
        // Any SF Symbol a scene names, as the native renderer draws it (AppSceneSymbolImages).
        func symbol(_ path: [String]) async -> PageResource? {
            await provider.resource(for: PageResourceRequest(prefix: AppsPanelsPageProvider.symbolPrefix, path: path,
                                                             url: URL(fileURLWithPath: "/")))
        }
        let cup = await symbol(["cup.and.saucer.png"])
        #expect(cup?.mimeType == "image/png" && cup?.data.isEmpty == false)
        #expect(await symbol(["cup.and.saucer"]) == nil, "only .png")
        #expect(await symbol(["%2E%2E%2Fsecret.png"]) == nil, "not a symbol name")
        #expect(await symbol([mountID, "cup.and.saucer.png"]) == nil, "one component")
    }
}

private final class ReloadHeard {
    var events: [JSONValue] = []
}
