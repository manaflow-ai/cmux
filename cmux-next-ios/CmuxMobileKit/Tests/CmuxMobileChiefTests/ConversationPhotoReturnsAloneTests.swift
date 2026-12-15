#if os(iOS)
import Foundation
import Testing
import UIKit
@testable import CmuxConversationCore
@testable import CmuxConversationUI

/// A photo or video returns to its bubble alone (Aziz, 2026-12-15, from a recording of an iPhone on
/// iOS 27: "there's a gray rect background when the video / image returns to position briefly").
///
/// On iOS 27 the viewer was presented with UIKit's zoom transition, which moves the viewer's whole
/// page: on the way back the page showed as a gray rounded rectangle around the picture, over the
/// messages beside the bubble. The viewer is carried by the conversation's own flight on every iOS
/// (`ConversationPhotoZoomTransition`: only the picture moves, over the transcript), for a photo
/// and for a video. ChiefMediaOpenUITests reads the frames of the return.
///
/// The picture itself stays visible all the way back, as it did in that recording: on iOS 27 the
/// flight is opaque. With iOS 26's fade, Close blanked the screen for its first frames and the
/// picture only showed again at its bubble.
@MainActor
@Suite(.serialized)
struct ConversationPhotoReturnsAloneTests {
    @Test func aPhotoIsCarriedByItsOwnFlightNotByThePage() throws {
        try expectOwnFlight(video: nil)
    }

    @Test func aVideoIsCarriedByItsOwnFlightNotByThePage() throws {
        // The viewer only needs the file's address here: nothing plays in this test.
        try expectOwnFlight(video: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("returns-alone.mov"))
    }

    @Test func aPhotoStaysVisibleFromTheFirstFrameOfItsReturn() async throws {
        try await expectVisibleReturn(video: nil)
    }

    @Test func aVideoStaysVisibleFromTheFirstFrameOfItsReturn() async throws {
        try await expectVisibleReturn(video: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("returns-alone.mov"))
    }

    /// Opens the viewer, lets it land, taps Close's action and reads the flight on its first frame.
    private func expectVisibleReturn(video: URL?) async throws {
        let controller = ConversationViewController(store: ConversationStore(backend: ReturnQuietBackend()))
        defer { controller.store.stop() }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.isHidden = false
        defer {
            controller.presentedViewController?.dismiss(animated: false)
            window.isHidden = true
        }
        controller.view.layoutIfNeeded()
        let bubble = UIImageView(image: Self.picture(CGSize(width: 120, height: 260)))
        bubble.frame = CGRect(x: 262, y: 300, width: 120, height: 260)
        controller.view.addSubview(bubble)
        controller.presentPhotoViewer(from: bubble, video: video)
        let viewer = try #require(controller.presentedViewController as? ConversationPhotoViewerController, "the viewer opened")
        try await Self.wait("the viewer landed") { !viewer.isBeingPresented && Self.flight(in: window) == nil }
        #expect(bubble.alpha == 1, "the bubble shows again under the open viewer's page")

        viewer.dismiss(animated: true)
        try await Self.wait("the flight back began") { Self.flight(in: window) != nil }
        let flight = try #require(Self.flight(in: window))
        // The flight's first frame is drawn before the display's next one: what it shows is what
        // the person sees the moment Close is tapped.
        if viewer.style == .topBar27 {
            #expect(flight.alpha == 1, "the picture is whole on the first frame of its return (iOS \(UIDevice.current.systemVersion))")
            #expect(flight.carriesLiveVideo == (video != nil), "a video's playing frame flies back, over its poster")
        } else {
            #expect(flight.alpha < 1, "iOS 26 fades the bubble's content in with the transcript")
            #expect(!flight.carriesLiveVideo)
        }
        #expect(viewer.photoView.isHidden, "the viewer's own picture is away while the flight carries it")
        #expect(bubble.alpha == 0, "the bubble is empty until the picture lands: it never shows twice")

        try await Self.wait("the picture landed") { controller.presentedViewController == nil && Self.flight(in: window) == nil }
        #expect(bubble.alpha == 1, "the bubble has its picture back")
    }

    private static func flight(in view: UIView) -> ConversationPhotoFlightView? {
        if let flight = view as? ConversationPhotoFlightView { return flight }
        for child in view.subviews {
            if let found = flight(in: child) { return found }
        }
        return nil
    }

    private static func wait(_ what: String, _ done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !done() {
            try #require(ContinuousClock.now < deadline, "timed out waiting: \(what)")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func expectOwnFlight(video: URL?) throws {
        let controller = ConversationViewController(store: ConversationStore(backend: ReturnQuietBackend()))
        defer { controller.store.stop() }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = controller
        window.isHidden = false
        defer {
            controller.presentedViewController?.dismiss(animated: false)
            window.isHidden = true
        }
        controller.view.layoutIfNeeded()
        // A bubble's picture, much smaller than the page: the shape the page showed around.
        let bubble = UIImageView(image: Self.picture(CGSize(width: 120, height: 260)))
        bubble.frame = CGRect(x: 262, y: 300, width: 120, height: 260)
        controller.view.addSubview(bubble)

        controller.presentPhotoViewer(from: bubble, video: video)

        let viewer = try #require(controller.presentedViewController as? ConversationPhotoViewerController, "the viewer opened")
        #expect(viewer.isVideo == (video != nil))
        // The conversation's flight carries the picture, and the transcript stays under the viewer
        // for the page to fade over.
        #expect(viewer.transitioningDelegate is ConversationPhotoZoomTransition, "the picture's own flight opens and closes the viewer")
        #expect(viewer.transitioningDelegate === controller.photoTransition, "the conversation keeps the flight for the way back")
        #expect(viewer.modalPresentationStyle == .overFullScreen, "the transcript stays under the viewer")
        if #available(iOS 18.0, *) {
            #expect(viewer.preferredTransition == nil, "no system transition moves the viewer's page (iOS \(UIDevice.current.systemVersion))")
        }
        // The drag down is the viewer's own on every iOS: the picture follows the finger, the page fades.
        viewer.loadViewIfNeeded()
        #expect(viewer.view.gestureRecognizers?.contains { $0.name == "conversation.photoViewer.dismissDrag" } == true,
                "the viewer's own drag to dismiss")
    }

    private static func picture(_ size: CGSize) -> UIImage {
        UIGraphicsImageRenderer(size: size).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }
}

private final class ReturnQuietBackend: ConversationBackend, Sendable {
    func events() -> AsyncStream<ConversationBackendEvent> { AsyncStream { $0.finish() } }
    func history(beforeSeq: Int?, limit: Int) async throws -> ConversationHistoryPage {
        .init(messages: [], hasMore: false)
    }
    private var unsupported: ConversationBackendError { .init(code: -1, message: "No writes in this test") }
    func send(_ draft: ConversationOutgoingDraft) async throws -> ConversationMessage { throw unsupported }
    func react(messageID: String, reaction: ConversationReaction?) async throws -> ConversationMessage { throw unsupported }
    func edit(messageID: String, text: String) async throws -> ConversationMessage { throw unsupported }
    func unsend(messageID: String) async throws -> ConversationMessage { throw unsupported }
    func setTyping(_ isTyping: Bool) async {}
    func markRead(upToSeq: Int) async {}
    func uploadImage(_ data: Data, mimeType: String) async throws -> ConversationAttachment { throw unsupported }
    func close() {}
}
#endif
