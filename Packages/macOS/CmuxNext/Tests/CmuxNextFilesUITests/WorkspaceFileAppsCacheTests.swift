import CmuxNextCompat
import CmuxNextFiles
@testable import CmuxNextFilesUI
import Foundation
import Testing
import UniformTypeIdentifiers

@MainActor
struct WorkspaceFileAppsCacheTests {
    private nonisolated final class ProbeBox: Sendable {
        nonisolated struct State {
            var now: ContinuousClock.Instant
            var list: OpenWithList
            var calls = 0
        }

        let state: Mutex<State>

        init(start: ContinuousClock.Instant, list: OpenWithList) {
            self.state = Mutex(State(now: start, list: list))
        }
    }

    @Test func openWithListCachesPerUTTypeAndRefreshesStaleOffMain() async {
        let start = ContinuousClock.now
        let textEdit = OpenWithApp(url: URL(fileURLWithPath: "/System/Applications/TextEdit.app"), bundleID: "com.apple.TextEdit", name: "TextEdit")
        let cursor = OpenWithApp(url: URL(fileURLWithPath: "/Applications/Cursor.app"), bundleID: "com.todesktop.cursor", name: "Cursor")
        let initial = OpenWithList(defaultApp: textEdit, apps: [textEdit])
        let updated = OpenWithList(defaultApp: cursor, apps: [cursor, textEdit])
        let box = ProbeBox(start: start, list: initial)

        let provider = WorkspaceFileApps(
            ttl: .seconds(30),
            now: { box.state.withLock { $0.now } },
            compute: { _ in
                box.state.withLock { state in
                    state.calls += 1
                    return state.list
                }
            }
        )

        // Two different filenames with the same `.txt` UTType share the cached LaunchServices result.
        let a = await provider.openWithList(forFileNamed: "notes.txt", isDirectory: false)
        let b = await provider.openWithList(forFileNamed: "readme.txt", isDirectory: false)
        #expect(a == initial)
        #expect(b == initial)
        #expect(box.state.withLock { $0.calls } == 1)

        // Past TTL: returns cached list immediately and refreshes once in background.
        box.state.withLock { state in
            state.now = start + .seconds(31)
            state.list = updated
        }
        let stale = await provider.openWithList(forFileNamed: "notes.txt", isDirectory: false)
        #expect(stale == initial)

        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if box.state.withLock({ $0.calls >= 2 }) {
                let fresh = await provider.openWithList(forFileNamed: "notes.txt", isDirectory: false)
                if fresh == updated { break }
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(box.state.withLock { $0.calls } == 2)
        #expect(await provider.openWithList(forFileNamed: "notes.txt", isDirectory: false) == updated)
    }
}
