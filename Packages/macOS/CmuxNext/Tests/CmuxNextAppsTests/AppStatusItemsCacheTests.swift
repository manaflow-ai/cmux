@testable import CmuxNextApps
import Foundation
import Testing

@MainActor
@Suite(.serialized)
struct AppStatusItemsCacheTests {
    private final class StubTransport: AppsTransport {
        var availability: AppsAvailability = .available(epoch: 1)
        var onEvent: ((AppsTransportEvent) -> Void)?

        func start() {}
        func list() async throws(AppsTransportError) -> AppsListReply { AppsListReply(revision: 1, apps: []) }
        func storeCall(_ op: String) async throws(AppsTransportError) -> AppJSON { .object([:]) }
        func set(app: String, change: AppChange, origin: AppOrigin, idempotencyKey: String) async throws(AppsTransportError) -> AppRecord {
            throw AppsTransportError(message: "unused")
        }
        func mount(app: String, interface: String, mountID: String, context: AppJSON) async throws(AppsTransportError) {}
        func unmount(mountID: String) async throws(AppsTransportError) {}
        func dispatch(mountID: String, node: String, event: String, payload: AppJSON) async throws(AppsTransportError) {}
        func run(app: String, op: String, args: AppJSON, origin: AppOrigin, idempotencyKey: String) async throws(AppsTransportError) -> AppJSON { .null }
        func logs(app: String, follow: Bool) async throws(AppsTransportError) -> [AppLogLine] { [] }
    }

    private func makeItem(app: String, title: String, place: String) throws -> AppStatusItem {
        let json: AppJSON = [
            "app": .string(app),
            "extension": .string(app),
            "title": .string(title),
            "symbol": .string("bolt"),
            "place": .string(place),
        ]
        return try #require(AppStatusItem(json: json))
    }

    @Test func applySkipsIdenticalListsAndCachesEntriesByPlace() throws {
        let client = AppsClient(transport: StubTransport())
        let status = AppStatusItems(client: client)
        let a = try makeItem(app: "local/a", title: "Alpha", place: "titlebar")
        let b = try makeItem(app: "local/b", title: "Beta", place: "menuBar")

        // Empty list repeat is a no-op.
        status.apply([])
        #expect(status.applyCount == 0)

        status.apply([a, b])
        #expect(status.applyCount == 1)
        #expect(status.entries(at: .titlebar).map(\.item) == [a])
        #expect(status.entries(at: .menuBar).map(\.item) == [b])

        // Repeat apply with identical items skips dictionary/array churn.
        status.apply([a, b])
        #expect(status.applyCount == 1)

        // Moving an item to another place updates cached per-place slices cleanly.
        let movedA = try makeItem(app: "local/a", title: "Alpha", place: "menuBar")
        status.apply([movedA, b])
        #expect(status.applyCount == 2)
        #expect(status.entries(at: .titlebar).isEmpty)
        #expect(status.entries(at: .menuBar).map(\.item) == [movedA, b])
    }
}
