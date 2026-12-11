import AppKit
import CmuxNextDaemon
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextTestSupport
import Testing

/// A late chats.page answer invalidates the first cover after the spare has gone to sleep: the spare takes its
/// replacement cover for a person who acts, at rest, and no frame per answer (`AgentPaneParkedSpares`).
@MainActor @Suite(.closesItsWindows, .serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct NewTabSpareVisibilityTests {
    @Test func aParkedSpareTakesItsReplacementCoverOnceThePersonActed() async throws {
        try await PasswordManagerRouteTests.withApp { services, _ in
            let window = try #require(services.windows.active?.window)
            window.orderFrontRegardless()
            let pool = services.newTabSpares
            pool.dropAll()
            let directory = FileManager.default.temporaryDirectory.appending(path: "new-tab-visibility-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let file = directory.appending(path: "index.html")
            try Data("<html><body>New Tab capture fixture</body></html>".utf8).write(to: file)
            var nextFrames: [() -> Void] = []
            var snapshots: [NSImage] = []
            var fixtureView: AgentPaneView?
            var adoptedView: AgentPaneView?
            let captureID = UUID().uuidString
            defer {
                pool.makeSpare = nil
                pool.dropAll()
                adoptedView?.close()
                for frame in nextFrames { frame() }
                // Release test-owned captures while late tasks finish, without falling back to
                // the real compositor after the fixture has closed.
                fixtureView?.redraw.nextFrameOverride = { $0() }
                fixtureView?.redraw.snapshotOverride = { nil }
                try? FileManager.default.removeItem(at: directory)
            }
            // An inert page cannot race the synthetic chats answer with a real bridge response.
            // Drive frame and snapshot delivery, but keep the pool's real ownership callbacks.
            pool.makeSpare = { page in
                let model = AgentPaneModel(host: services.agentTabs.host, newTab: page)
                AgentPaneNewTabFrame.shared.pageMade(model)
                AgentPaneNewTabFrame.shared.chatsAnswered(
                    .init(chats: [], nextCursor: nil, ready: true, enabled: true, design: captureID),
                    query: .init(text: nil, cursor: nil, limit: 50), to: model)
                guard let view = AgentPaneView(model: model, source: .bundled(file)) else { return nil }
                fixtureView = view
                view.redraw.nextFrameOverride = { nextFrames.append($0) }
                view.redraw.snapshotOverride = { [weak view] in
                    guard let view else { return nil }
                    // As large as the page's own picture is: its area under the pool's address row, not the pane
                    // (a picture given at the pane's size hid that no real one was kept, 2026-12-07).
                    let image = NSImage(size: view.pictureArea.size, flipped: false) { rect in
                        NSColor.red.setFill()
                        rect.fill()
                        return true
                    }
                    snapshots.append(image)
                    return image
                }
                return view
            }
            pool.retarget(window)
            pool.prewarm()
            pool.start()
            try await PasswordManagerRouteTests.until({ pool.spare != nil })
            let view = try #require(pool.spare?.view), host = try #require(view.superview)
            // The first remembered cover also uses the injected snapshot, with no compositor.
            view.model.markPainted()
            try await PasswordManagerRouteTests.until({ !snapshots.isEmpty })
            #expect(!view.isHidden, "the parked spare must keep its renderer warm after its cover is captured")
            let frames = AgentPaneNewTabFrame.shared
            let appearance = host.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])
            let initial = try #require(snapshots.last)
            try #require(view.showsToolbarRow && view.pictureArea.minY > 0, "fixture: the parked spare has no address row over its page")
            #expect(view.redraw.takeRememberedPicture(size: view.frame.size, appearance: appearance)?.image === initial)
            // A first-page response arrives after the initial cover was taken, and nobody touches the app: the parked
            // page gives no frame and takes no cover (each one a show and a hide of a page nobody sees, per answer).
            frames.chatsAnswered(.init(chats: [], nextCursor: nil, ready: true, enabled: true, design: captureID + "-replacement"),
                                 query: .init(text: nil, cursor: nil, limit: 50), to: view.model)
            #expect(frames.picture(size: host.bounds.size, appearance: appearance) == nil)
            let beforeReplacement = snapshots.count
            frames.capture(view, in: host)
            #expect(!view.redraw.givesNewTabFrame, "an answer of the chat list started a frame capture of the parked spare")
            #expect(!view.isHidden, "the parked spare must keep its renderer warm")

            // The person presses a key: the cover is taken again, once, when they and the list rested.
            pool.parked.quiet = .milliseconds(40)
            (pool.parked.content.settle, pool.parked.content.long) = (.milliseconds(40), .milliseconds(120))
            let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                    context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))
            services.inputDispatch.dispatching(key) {}
            #expect(snapshots.count == beforeReplacement, "the cover was taken in the key's own turn")
            try await PasswordManagerRouteTests.until({ frames.picture(size: host.bounds.size, appearance: appearance) != nil },
                                                      report: { "no cover followed the person's input: \(pool.parked.report())" })
            #expect(!view.isHidden, "the replacement cover must leave the parked renderer warm")
            let kept = try #require(frames.picture(size: host.bounds.size, appearance: appearance))
            let cover = kept.image
            #expect(cover.isValid && cover.size == view.pictureArea.size && kept.page == view.pictureArea, "the replacement must be a usable cover, in the page's area")
            try #require(snapshots.count == beforeReplacement + 1, "one picture per cover: \(snapshots.count - beforeReplacement)")
            #expect(cover === snapshots.last, "the shared cover must be the replacement snapshot")
            #expect(view.redraw.takeRememberedPicture(size: view.frame.size, appearance: appearance)?.image === snapshots.last,
                    "the parked page must remember its replacement cover while staying warm")

            // Adoption ends the page's part in the pool's covers: a later answer of the list is the tab's own business.
            let adopted = try #require(pool.take(for: window, size: view.frame.size)?.view)
            adoptedView = adopted
            #expect(adopted === view)
            #expect(view.redraw.newTabFrameCaptureChanged == nil)
            #expect(!view.isHidden, "the adopted page was hidden")
        }
    }
}
