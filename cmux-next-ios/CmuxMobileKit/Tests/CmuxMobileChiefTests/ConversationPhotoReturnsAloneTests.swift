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

    @Test func aPhotoIsWholeOnTheFirstFrameOfItsWayOutAndBack() throws {
        try expectWholeFirstFrames(video: nil)
    }

    @Test func aVideoIsWholeOnTheFirstFrameOfItsWayOutAndBack() throws {
        try expectWholeFirstFrames(video: URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("returns-alone.mov"))
    }

    /// Runs the flight's own first frame, out and back, and reads what it draws. The flight draws
    /// that frame itself, before the display's next one, so it is what the person sees the moment
    /// the bubble or Close is tapped. (No display ticks in this test: nothing here waits for one.)
    private func expectWholeFirstFrames(video: URL?) throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.isHidden = false
        defer { window.isHidden = true }
        let transcript = UIView(frame: window.bounds)
        window.addSubview(transcript)
        let bubble = UIImageView(image: Self.picture(CGSize(width: 120, height: 260)))
        bubble.frame = CGRect(x: 262, y: 300, width: 120, height: 260)
        transcript.addSubview(bubble)
        let container = UIView(frame: window.bounds)
        window.addSubview(container)

        for opening in [true, false] {
            let way = opening ? "out" : "back"
            let viewer = ConversationPhotoViewerController(image: Self.picture(CGSize(width: 120, height: 260)), video: video)
            let transition = ConversationPhotoZoomTransition(
                source: ConversationPhotoSource(view: bubble, side: .trailing, tailed: true, isVideo: video != nil))
            if opening {
                _ = transition.animationController(forPresented: viewer, presenting: viewer, source: viewer)
            } else {
                // Open and at rest, as when Close is tapped.
                viewer.view.frame = container.bounds
                container.addSubview(viewer.view)
                viewer.view.layoutIfNeeded()
                _ = transition.animationController(forDismissed: viewer)
            }
            let context = ReturnTransitionContext(container: container, viewer: viewer, opening: opening)
            transition.animateTransition(using: context)

            let flight = try #require(container.subviews.compactMap { $0 as? ConversationPhotoFlightView }.first, "the flight \(way) began")
            if viewer.style == .topBar27 {
                #expect(flight.alpha == 1, "the picture is whole on the first frame of its way \(way) (iOS \(UIDevice.current.systemVersion))")
                #expect(flight.carriesLiveVideo == (video != nil && !opening), "a video's playing frame flies back over its poster")
            } else {
                #expect(flight.alpha == 0, "iOS 26 fades the picture in from nothing on its way \(way)")
                #expect(!flight.carriesLiveVideo)
            }
            #expect(viewer.photoView.isHidden, "the viewer's own picture is away while the flight carries it (\(way))")
            #expect(bubble.alpha == 0, "the bubble is empty while its picture is away: it never shows twice (\(way))")
            #expect(!context.completed, "the flight is still on its way \(way)")

            flight.removeFromSuperview()
            viewer.view.removeFromSuperview()
            bubble.alpha = 1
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

/// The transition's context, as UIKit hands it over: the container, the viewer on its way in or out.
@MainActor
private final class ReturnTransitionContext: NSObject, UIViewControllerContextTransitioning {
    let containerView: UIView
    private let viewer: UIViewController
    private let opening: Bool
    private(set) var completed = false

    init(container: UIView, viewer: UIViewController, opening: Bool) {
        containerView = container
        self.viewer = viewer
        self.opening = opening
    }

    var isAnimated: Bool { true }
    var isInteractive: Bool { false }
    var transitionWasCancelled: Bool { false }
    var presentationStyle: UIModalPresentationStyle { .overFullScreen }
    var targetTransform: CGAffineTransform { .identity }
    func updateInteractiveTransition(_ percentComplete: CGFloat) {}
    func finishInteractiveTransition() {}
    func cancelInteractiveTransition() {}
    func pauseInteractiveTransition() {}
    func completeTransition(_ didComplete: Bool) { completed = true }
    func viewController(forKey key: UITransitionContextViewControllerKey) -> UIViewController? {
        key == (opening ? .to : .from) ? viewer : nil
    }
    func view(forKey key: UITransitionContextViewKey) -> UIView? {
        key == (opening ? .to : .from) ? viewer.view : nil
    }
    func initialFrame(for vc: UIViewController) -> CGRect { containerView.bounds }
    func finalFrame(for vc: UIViewController) -> CGRect { containerView.bounds }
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
