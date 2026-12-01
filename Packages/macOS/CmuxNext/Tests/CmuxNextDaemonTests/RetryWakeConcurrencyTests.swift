import CmuxNextCompat
import Foundation
import Testing
@testable import CmuxNextDaemon

/// Arms that overlap (a vnode event moving the watch while a failed attempt rebaselines) must leave one live source
/// and close every other descriptor; a process's own temp files must not wake a watch on `$TMPDIR`.
@Suite(.timeLimit(.minutes(1))) struct RetryWakeConcurrencyTests {
    /// Descriptors opened (``RetryWakeProbe/folderChosen``) less those closed.
    private final class Open: Sendable {
        private let count = Mutex(0)
        func add(_ delta: Int) { count.withLock { $0 += delta } }
        var value: Int { count.withLock { $0 } }
    }

    @Test func overlappingArmsCloseEveryDescriptorTheyDoNotKeep() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("retry-wake-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home", isDirectory: true)
        let open = Open()
        let wake = RetryWake(owner: "RetryWakeConcurrencyTests",
                             probe: RetryWakeProbe(folderChosen: { _ in open.add(1) }, descriptorClosed: { open.add(-1) }))
        wake.watch(file: home.appendingPathComponent("acpmux.sock").path)
        // The socket's folder made and removed while many attempts rebaseline at once: each arm moves the watch.
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for _ in 0..<200 {
                    try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
                    try? FileManager.default.removeItem(at: home)
                }
            }
            for _ in 0..<8 {
                group.addTask { for _ in 0..<200 { _ = wake.rebaseline() } }
            }
        }
        #expect(open.value >= 1, "one watch stays armed")
        wake.unwatch()
        let deadline = ContinuousClock.now + .seconds(10)
        while open.value != 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(open.value == 0, "\(open.value) watched-folder descriptors leaked")
    }

    /// The temp file each spawned CLI call writes is made in a folder of its own, not `$TMPDIR` itself, where a
    /// socket's watch would wake for it (the app spawning `cmux cloud api` many times a second).
    @Test func spawnOutputIsNotWrittenInTheTempFolderItself() throws {
        let folder = URL(fileURLWithPath: TempOutput.folder).standardizedFileURL.path
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).standardizedFileURL.path
        #expect(folder != tmp)
        _ = try TempOutput()
    }
}
