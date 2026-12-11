import CmuxNextCompat
import Foundation
import Testing
@testable import CmuxNextDaemon

/// Arms that overlap (a vnode event moving the watch while a failed attempt rebaselines) must leave one live source
/// and close every other descriptor; other entries of the socket's folder do not wake it.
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

    /// Other entries of the socket's folder (each spawned CLI call's `cmux-next-proc.XXXXXX` temp file, made and
    /// unlinked in `$TMPDIR`) do not wake the retry: only the socket's own identity does.
    @Test func otherEntriesOfTheSocketsFolderDoNotWakeTheWait() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("retry-wake-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let socket = root.appendingPathComponent("cmux.sock").path
        #expect(FileManager.default.createFile(atPath: socket, contents: Data()))
        let wake = RetryWake(owner: "RetryWakeConcurrencyTests")
        wake.watch(file: socket)
        #expect(wake.rebaseline() != .unwatched)
        for index in 0..<50 {
            let path = root.appendingPathComponent("cmux-next-proc.\(index)").path
            #expect(FileManager.default.createFile(atPath: path, contents: Data("x".utf8)))
            #expect(unlink(path) == 0)
        }
        let cause = await wake.awaitWake(delay: .milliseconds(500), clock: ContinuousClock())
        #expect(cause == .timer, "a temp file beside the socket woke the retry")
    }
}
