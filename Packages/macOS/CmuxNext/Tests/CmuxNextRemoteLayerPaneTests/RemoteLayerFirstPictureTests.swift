import AppKit
@testable import CmuxNextRemoteLayerPane
import CmuxNextWakeupsTestSupport
import CmuxRemoteLayerWire
import Testing

/// A helper's picture first shows once the helper drew the size the pane has now. 2026-12-17: a map helper opened in a
/// tab showed small, in the pane's bottom-left corner, for 4 frames before it filled the pane. It ran at its own
/// 400 x 300 until the tab was shown and cmux said hello, and its context reached cmux before its picture of the
/// pane's size was committed: cmux showed the context as it came.
@MainActor @Suite(.serialized)
struct RemoteLayerFirstPictureTests {
    typealias Stand = RemoteLayerPaneSessionTests

    /// A session in a 480 x 320 pane whose stand-in helper got `hello` and said `ready`.
    static func greeted(_ clock: ManualClock) async throws -> (RemoteLayerPaneSession, Stand.StandInHelper, NSWindow) {
        let launcher = Stand.StandInLauncher()
        let session = RemoteLayerPaneSession(source: Stand.source, launcher: launcher, clock: clock)
        let window = Stand.host(session)
        try await Stand.until { launcher.helpers.count == 1 }
        let helper = try #require(launcher.helpers.first)
        try await Stand.until { helper.messages.contains { $0.type == "hello" } }
        helper.send(.ready(.init(pid: 42, name: "Stand In")))
        return (session, helper, window)
    }

    /// Everything the helper sent before this is handled (messages arrive in order).
    static func handled(_ session: RemoteLayerPaneSession, _ helper: Stand.StandInHelper, mark: String) async throws {
        helper.send(.title(.init(text: mark)))
        try await Stand.until { session.title == mark }
    }

    /// The order an SDK helper built before this fix sends: `context` from the layout inside its resize, then, after
    /// the commit of the pane's size, `resized`.
    @Test func aContextIsNotShownBeforeTheHelperDrewThePanesSize() async throws {
        let clock = ManualClock()
        let (session, helper, window) = try await Self.greeted(clock)
        defer { window.close() }
        helper.send(.context(.init(id: 77)))
        try await Self.handled(session, helper, mark: "context sent")
        #expect(session.phase == .starting)
        #expect(session.view.statusState == "starting")
        #expect(session.view.contextID == 0)
        #expect(session.contextID == 77)
        #expect(session.report["context_held"] as? Bool == true)

        // A picture of the size the helper started at is not the pane's.
        helper.send(.resized(.init(width: 400, height: 300)))
        try await Self.handled(session, helper, mark: "own size drawn")
        #expect(session.phase == .starting)
        #expect(session.view.contextID == 0)

        helper.send(.resized(.init(width: 480, height: 320, canvasWidth: 2560, canvasHeight: 1440)))
        try await Stand.until { session.phase == .running }
        #expect(session.view.contextID == 77)
        #expect(session.view.statusState == "running")
        // Placed by the canvas the same `resized` named, from its first frame on screen: its top left at the pane's.
        #expect(session.view.picturePosition == CGPoint(x: 0, y: 320 - 1440))
        #expect(session.report["context_held"] as? Bool == false)
        #expect(session.report["first_picture_timeouts"] as? Int == 0)
    }

    /// A helper that never answers a size (no `resized`) still shows, once the wait passed and not before.
    @Test func aHelperThatNeverAnswersASizeShowsAfterTheWait() async throws {
        let clock = ManualClock()
        let (session, helper, window) = try await Self.greeted(clock)
        defer { window.close() }
        helper.send(.context(.init(id: 77)))
        try await Stand.until { RemoteLayerPaneReadyTests.asleep(clock, until: RemoteLayerFirstPicture.wait) }
        #expect(session.phase == .starting)
        #expect(session.view.contextID == 0)

        clock.advance(by: RemoteLayerFirstPicture.wait)
        try await Stand.until { session.phase == .running }
        #expect(session.view.contextID == 77)
        #expect(session.report["first_picture_timeouts"] as? Int == 1)
    }

    /// The video's case: a tab opened unselected. Its helper runs, at a size of its own, with no `hello` until the
    /// pane's view is in a window; the `hello` then carries the pane's size and scale, and the picture shows for it.
    @Test func aPaneShownLaterSaysHelloWithItsSizeThenAndShowsThePictureOfThatSize() async throws {
        let clock = ManualClock()
        let launcher = Stand.StandInLauncher()
        let session = RemoteLayerPaneSession(source: Stand.source, launcher: launcher, clock: clock)
        try await Stand.until { launcher.helpers.count == 1 }
        let helper = try #require(launcher.helpers.first)
        helper.send(.ready(.init(pid: 42, name: "Stand In")))
        helper.send(.resized(.init(width: 400, height: 300)))
        helper.send(.context(.init(id: 77)))
        try await Self.handled(session, helper, mark: "running unseen")
        // No size was sent, so none can be awaited: the context is held with no deadline.
        #expect(!helper.messages.contains { $0.type == "hello" })
        #expect(session.phase == .starting)
        #expect(session.view.contextID == 0)
        #expect(!RemoteLayerPaneReadyTests.asleep(clock, until: RemoteLayerFirstPicture.wait))

        let window = Stand.host(session)
        defer { window.close() }
        try await Stand.until { helper.messages.contains { $0.type == "hello" } }
        guard case .hello(let hello)? = helper.messages.first(where: { $0.type == "hello" }) else {
            Issue.record("no hello")
            return
        }
        #expect(hello.geometry.width == 480)
        #expect(hello.geometry.height == 320)
        #expect(hello.geometry.scale >= 1)
        try await Self.handled(session, helper, mark: "hello sent")
        #expect(session.phase == .starting)
        #expect(session.view.contextID == 0)

        helper.send(.resized(.init(width: 480, height: 320)))
        try await Stand.until { session.phase == .running }
        #expect(session.view.contextID == 77)
        #expect(session.report["first_picture_timeouts"] as? Int == 0)
    }

    /// The pane changed size while its first picture was awaited: the picture shows for the newest size sent.
    @Test func aPaneResizedWhileItWaitsShowsThePictureOfItsNewestSize() async throws {
        let clock = ManualClock()
        let (session, helper, window) = try await Self.greeted(clock)
        defer { window.close() }
        helper.send(.context(.init(id: 77)))
        try await Self.handled(session, helper, mark: "context sent")
        var wider = try #require(session.view.hello()).geometry
        wider.width += 40
        session.sendGeometry(wider, sizeChanged: true, fenceSource: nil)
        try await Stand.until { helper.messages.contains { if case .geometry = $0 { true } else { false } } }
        helper.send(.resized(.init(width: 480, height: 320)))
        try await Self.handled(session, helper, mark: "old size drawn")
        #expect(session.phase == .starting)
        #expect(session.view.contextID == 0)

        helper.send(.resized(.init(width: wider.width, height: wider.height)))
        try await Stand.until { session.phase == .running }
        #expect(session.view.contextID == 77)
    }

    /// Once a picture shows, a new context of the same run (the helper made its window again) shows as it comes, and a
    /// helper started again waits for its own first picture.
    @Test func aLaterContextShowsAtOnce_andARestartWaitsAgain() async throws {
        let clock = ManualClock()
        let (session, helper, window) = try await Self.greeted(clock)
        defer { window.close() }
        helper.send(.resized(.init(width: 480, height: 320)))
        helper.send(.context(.init(id: 77)))
        try await Stand.until { session.view.contextID == 77 }
        helper.send(.context(.init(id: 78)))
        try await Stand.until { session.view.contextID == 78 }
        #expect(session.phase == .running)

        session.start()
        #expect(session.view.contextID == 0)
        #expect(session.report["context_held"] as? Bool == false)
    }
}
