import CmuxNextHomeEngine
import Darwin
import Foundation
import Testing

@Suite(.timeLimit(.minutes(1)))
struct HomeSidebarLaunchCacheOffMainTests {
    @Test @MainActor func cachedSchemaAndInboxKeysStayStable() {
        #expect(HomeSidebarLaunchSnapshot.schema.count == 16)
        let local = HomeInboxSource(owners: ["local"])
        let cloud = HomeInboxSource(owners: ["cloud"])
        #expect(HomeSidebarLaunchSnapshot.key(local) == HomeSidebarLaunchSnapshot.key(local))
        #expect(HomeSidebarLaunchSnapshot.key(cloud) == HomeSidebarLaunchSnapshot.key(cloud))
        #expect(HomeSidebarLaunchSnapshot.key(local) != HomeSidebarLaunchSnapshot.key(cloud))
    }

    @Test func saveAndFlushSkipsRedundantDiskWriteForUnchangedSnapshot() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-launch-cache-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("sidebar.json")

        let cache = HomeSidebarLaunchCache(url: url)
        let first = HomeSidebarLaunchSnapshot(account: "me", chiefHarnesses: ["main": "claude"])
        cache.save(first)
        cache.flush()

        var before = stat()
        #expect(stat(url.path, &before) == 0)

        // Saving an equal snapshot must not rewrite the file atomically (inode stays identical).
        cache.save(first)
        cache.flush()
        var afterSame = stat()
        #expect(stat(url.path, &afterSame) == 0)
        #expect(before.st_ino == afterSame.st_ino)

        // Saving a changed snapshot writes the new file and reloads cleanly.
        let second = HomeSidebarLaunchSnapshot(account: "me", chiefHarnesses: ["main": "codex"])
        cache.save(second)
        cache.flush()
        #expect(HomeSidebarLaunchCache(url: url).load(account: "me") == second)
    }
}
