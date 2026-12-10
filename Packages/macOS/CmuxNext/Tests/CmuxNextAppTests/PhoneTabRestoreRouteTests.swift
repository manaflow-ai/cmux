import AppKit
import CmuxNextPhone
import Foundation
import Testing
@testable import CmuxNextApp
@testable import CmuxNextDaemon

/// A phone tab opened on a named phone (`cmux phone show sim:<udid>`) was made with no route: the
/// store page tab asks its provider for the route before it makes the view, and the phone the
/// next tab shows (`nextDevice`) was read only by the view. The daemon keeps a page tab's route
/// as it was made (`page-tab-route-v1`), so after a relaunch the tab came back on the Mac's
/// default phone instead of the one it showed.
@MainActor @Suite(.serialized, .timeLimit(.minutes(2)))
struct PhoneTabRestoreRouteTests {
    static let device = PhoneDeviceID(mode: .simulator, raw: "4D826491-9D4C-463B-983A-FA0438A69497")

    @Test func aPhoneTabOpenedOnANamedPhoneIsMadeWithItsRouteAndComesBackOnIt() async throws {
        let fixture = try CloudFileRoutingTests.fixture(localPane: true)
        defer { fixture.close() }
        let services = fixture.services, daemon = fixture.pane.daemon
        let identity = DaemonIdentity(capabilities: ["page-tabs-v1", "page-tab-route-v1"], generation: "phone-restore-route")
        daemon.store.noteHandshake(identity)
        daemon.store.connectionState = .connected(identity)
        let folder = FileManager.default.temporaryDirectory.appending(path: "phone-restore-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let page = PhonePageTab(phones: PhoneService(backend: NoPhones(), recordings: folder.appending(path: "recordings"),
                                                     scratch: folder.appending(path: "scratch")))
        services.pages.register(page)
        var routes: [String?] = []
        services.pages.createStoreTab = { _, _, _, route, _, _ in
            routes.append(route)
            return (PageTabCreated(key: "phone-tab", surface: 91), nil)
        }

        // What `phone.show` does for a phone no tab shows: names it, then opens the page's tab.
        page.nextDevice = Self.device
        let view = try #require(services.pages.openStoreTab(.phone, in: fixture.pane, window: fixture.controller, focus: false))
        page.nextDevice = nil
        try await PasswordManagerRouteTests.until({ !routes.isEmpty }, report: { "the phone tab was not created" })
        let route = try #require(routes.first ?? nil, "a phone tab must be made with its phone's route, or it comes back on another phone")
        #expect(route == Self.device.description)
        #expect((view.content as? PhoneTabView)?.route == route)

        // The relaunch: the daemon lists the tab with that route; this Mac's tab shows that phone.
        var back = TabSnapshot(surface: 92, tabResourceID: ResourceID(rawValue: "tab_phone_back"), kind: .conversation,
                               title: "about:blank", browserRenderer: "frontend")
        back.conversation = ConversationTabRef(page: InternalPageID.phone.rawValue, route: route)
        let pane = PaneSnapshot(id: 1, tabs: [TabSnapshot(surface: 1, title: "Cloud terminal"), back])
        daemon.store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: "cloud-files", name: "Cloud",
                                                                               screens: [ScreenSnapshot(id: 1, layout: .leaf(1), panes: [pane])])]))
        let tab = try #require(daemon.store.tab(surface: 92))
        #expect(tab.page == InternalPageID.phone.rawValue)
        let restored = try #require(services.pages.view(forStoreTab: tab, in: daemon.store, local: true, window: fixture.controller))
        #expect((restored.content as? PhoneTabView)?.route == route)
        let key = try #require(services.pages.storeKey(of: tab.id))
        #expect(page.route(for: key) == route, "a restored tab keeps its route for the next relaunch")
    }

    @Test func aPhoneTabOpenedWithNoNamedPhoneIsMadeWithNoRoute() {
        let folder = FileManager.default.temporaryDirectory.appending(path: "phone-restore-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let page = PhonePageTab(phones: PhoneService(backend: NoPhones(), recordings: folder.appending(path: "recordings"),
                                                     scratch: folder.appending(path: "scratch")))
        // A new tab from the palette names no phone: no route, so a relaunch shows the default phone.
        #expect(page.route(for: LocalPageTab.makeKey(.phone)) == nil)
        // A restored route wins over a phone `phone.show` is about to name for another tab.
        let key = LocalPageTab.makeKey(.phone)
        page.restore(Self.device.description, for: key)
        page.nextDevice = PhoneDeviceID(mode: .simulator, raw: "OTHER")
        #expect(page.route(for: key) == Self.device.description)
    }
}

/// A Mac with no phones: every device call fails, so a tab's view stays on its route.
private struct NoPhones: PhoneBackend {
    struct Absent: Error {}
    func devices() async throws -> [PhoneDevice] { [] }
    func capabilities(for device: PhoneDevice) -> PhoneCapabilities { [] }
    func boot(_ id: PhoneDeviceID) async throws { throw Absent() }
    func shutdown(_ id: PhoneDeviceID) async throws { throw Absent() }
    func screenshot(_ id: PhoneDeviceID, to file: URL) async throws { throw Absent() }
    func startVideo(_ id: PhoneDeviceID, to file: URL) async throws -> any PhoneRunningCommand { throw Absent() }
    func startLog(_ id: PhoneDeviceID, to file: URL) async throws -> (any PhoneRunningCommand)? { nil }
    func send(_ input: PhoneInput, to id: PhoneDeviceID) async throws { throw Absent() }
    func accessibilityTree(_ id: PhoneDeviceID) async throws -> PhoneElement { throw Absent() }
    func logCommand(_ id: PhoneDeviceID) async throws -> [String] { throw Absent() }
    func appearance(_ id: PhoneDeviceID) async throws -> PhoneAppearance { throw Absent() }
}
