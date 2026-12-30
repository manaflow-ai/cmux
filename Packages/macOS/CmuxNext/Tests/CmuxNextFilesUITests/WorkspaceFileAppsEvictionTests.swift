import CmuxNextCompat
import CmuxNextFiles
@testable import CmuxNextFilesUI
import Foundation
import Testing
import UniformTypeIdentifiers

@Suite struct WorkspaceFileAppsEvictionTests {
    @Test func boundedFIFOEvictionRetainsRecentFileTypes() async {
        let now = ContinuousClock.now
        let calls = Mutex(0)
        let provider = WorkspaceFileApps(
            ttl: .seconds(60),
            maxEntries: 2,
            now: { now },
            compute: { _ in
                calls.withLock { $0 += 1 }
                return OpenWithList(defaultApp: nil, apps: [])
            }
        )

        _ = await provider.openWithList(forFileNamed: "a.txt", isDirectory: false)
        _ = await provider.openWithList(forFileNamed: "b.json", isDirectory: false)
        #expect(provider.cachedTypeCount == 2)
        #expect(calls.withLock { $0 } == 2)

        // Inserting a 3rd UTType evicts only the oldest (.plainText), keeping .json resident.
        _ = await provider.openWithList(forFileNamed: "c.png", isDirectory: false)
        #expect(provider.cachedTypeCount == 2)
        #expect(calls.withLock { $0 } == 3)

        _ = await provider.openWithList(forFileNamed: "other.json", isDirectory: false)
        #expect(calls.withLock { $0 } == 3)

        _ = await provider.openWithList(forFileNamed: "other.txt", isDirectory: false)
        #expect(calls.withLock { $0 } == 4)
    }
}
