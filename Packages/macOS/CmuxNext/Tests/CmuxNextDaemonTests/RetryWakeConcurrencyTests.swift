import CmuxNextCompat
import Darwin
import Foundation
import Testing
@testable import CmuxNextDaemon

/// ``RetryWake`` under overlapping calls and a busy watched folder: arms that overlap keep one
/// folder descriptor (none leak, none is left watching a stale folder), and entries that are not
/// the socket (the temp file each `cmux cloud api` call makes and unlinks in `$TMPDIR`,
/// ``TempOutput``) never wake the retry loop. The 10 s deadlines only end a failing run.
@Suite(.timeLimit(.minutes(1))) struct RetryWakeConcurrencyTests {
    private func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("retry-wake-c-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.resolvingSymlinksInPath()
    }

    /// The descriptors this process holds open on `root` or below it (the watch's folder descriptors).
    private func descriptors(under root: URL) -> Int {
        let prefix = root.path
        var count = 0
        for fd in 0..<Int32(getdtablesize()) {
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(fd, F_GETPATH, &buffer) == 0 else { continue }
            let path = String(cString: buffer)
            if path == prefix || path.hasPrefix(prefix + "/") { count += 1 }
        }
        return count
    }

    /// Waits until `condition` holds (a cancelled source closes its descriptor on the event queue).
    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    /// The lead for `cmux cloud api` spawning ~13 times a second: each call's temp file is made and
    /// unlinked in `$TMPDIR`, where daemon sockets are watched. Those vnode events must not wake
    /// the wait: only the socket's (or a companion's) identity changing does.
    @Test func tempFilesMadeAndUnlinkedBesideTheSocketDoNotWakeTheWait() async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let socket = root.appendingPathComponent("cmux.sock").path
        #expect(FileManager.default.createFile(atPath: socket, contents: Data()))
        let wake = RetryWake(owner: "RetryWakeConcurrencyTests")
        wake.watch(file: socket, companions: [socket + ".websocket.json"])
        guard case .present = wake.rebaseline() else {
            Issue.record("the socket is not present")
            return
        }
        let churn = Task.detached {
            for _ in 0..<300 {
                var template = Array((root.path + "/cmux-next-proc.XXXXXX").utf8CString)
                let fd = template.withUnsafeMutableBufferPointer { mkstemp($0.baseAddress!) }
                template.withUnsafeBufferPointer { _ = unlink($0.baseAddress!) }
                if fd >= 0 { _ = write(fd, "x", 1); close(fd) }
            }
        }
        let cause = await wake.awaitWake(delay: .milliseconds(600), clock: ContinuousClock())
        await churn.value
        #expect(cause == .timer, "a temp file made and unlinked beside the socket woke the retry loop")
    }

    /// Many threads re-watch and rebaseline one RetryWake at once while the folders on the way
    /// appear and vanish (each a re-arm on the vnode queue too): one folder descriptor stays open
    /// while watched, none once unwatched, and the watch left armed still wakes on the socket.
    @Test func overlappingArmsKeepOneDescriptorAndStillWake() async throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("a/b", isDirectory: true)
        let socket = home.appendingPathComponent("acpmux.sock").path
        let other = root.appendingPathComponent("a/other.sock").path
        let wake = RetryWake(owner: "RetryWakeConcurrencyTests")
        wake.watch(file: socket)
        DispatchQueue.concurrentPerform(iterations: 400) { index in
            switch index % 4 {
            case 0: wake.watch(file: index % 8 == 0 ? other : socket)
            case 1: wake.rebaseline()
            case 2: try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            default: try? FileManager.default.removeItem(at: root.appendingPathComponent("a"))
            }
        }
        try? FileManager.default.removeItem(at: root.appendingPathComponent("a"))
        wake.watch(file: socket)
        #expect(wake.rebaseline() == .missing)
        #expect(await eventually { descriptors(under: root) == 1 },
                "overlapping arms left \(descriptors(under: root)) folder descriptors open, not 1")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(atPath: socket, contents: Data()))
        let cause = await wake.awaitWake(delay: .seconds(10), clock: ContinuousClock())
        #expect(cause == .socket, "the watch left by overlapping arms did not see the socket")
        wake.unwatch()
        #expect(await eventually { descriptors(under: root) == 0 },
                "\(descriptors(under: root)) folder descriptors leaked after unwatch")
    }
}
