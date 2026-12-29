import AppKit
@testable import CmuxNextCloudUI
import Foundation
import Testing

@MainActor
@Suite(.serialized)
struct StaffFlagsSettingsViewCacheTests {
    private func makeService(payload: Data) -> StaffFlagsService {
        StaffFlagsService(
            credentials: {
                StaffFlagsService.Credentials(baseURL: URL(string: "https://relay.example.com")!, bearer: "token", team: nil)
            },
            transport: { request in
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (payload, response)
            }
        )
    }

    @Test func reloadSkipsRedundantStackRebuildsAndInvalidatesOnSnapshotChange() async throws {
        let json1 = Data("""
            {"staff_eligible":true,"effective":{"fast_ui":true},"personal_overrides":{},"definitions":[{"key":"fast_ui","type":"boolean","defaultValue":false}],"sources":{"fast_ui":"default"}}
            """.utf8)
        let service = makeService(payload: json1)
        let view = StaffFlagsSettingsView(service: service)
        defer { view.cancelTasks() }

        #expect(view.rebuildCount == 1)
        // Repeat reload while still hidden and unchanged is a cache hit.
        view.reload()
        #expect(view.rebuildCount == 1)

        // Loading a visible snapshot triggers rebuild once; repeat reload hits the cache.
        await service.refresh()
        let countAfterVisible = view.rebuildCount
        #expect(!view.isHidden)
        view.reload()
        #expect(view.rebuildCount == countAfterVisible)

        // External visibility drift invalidates the fast path and restores visibility.
        view.isHidden = true
        view.reload()
        #expect(view.rebuildCount == countAfterVisible + 1)
        #expect(!view.isHidden)
    }
}
