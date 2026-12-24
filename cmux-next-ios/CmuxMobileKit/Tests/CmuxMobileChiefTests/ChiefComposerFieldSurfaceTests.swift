#if os(iOS)
import CmuxMobileSupport
import Foundation
import Testing
import UIKit
import UIKit.UIGestureRecognizerSubclass
@testable import CmuxConversationCore
import CmuxConversationGeometry
@testable import CmuxConversationUI

/// Chief's and New Message's message box (one `ConversationComposerView`) on iOS 26: Liquid Glass
/// draws a shape by its own height, and the field read fill 19 and rim 46-47 at one line, 28 and
/// 58-60 at three, 16 and 54-55 from about nine on (iOS 26.5, over black). Over a dark background
/// a draft taller than the glass keeps that one-line look (`ConversationComposerBacking`, 64 pt: two
/// lines) draws the look itself (`fieldSurface`, the shared `ComposerFieldLook` the terminal's field
/// draws too) with its glass off; up to that height, over a light background, and on iOS 27, the
/// field is the system's glass. Drawn at one line too, its even rim changed to the glass's own (lit
/// at two corners) as soon as a message came behind the field (a phone on iOS 26, 2026-12-12).
/// ComposerTallRimUITests reads the pixels at every line, ChiefComposerRimUITests around the corners.
@MainActor
@Suite(.serialized)
struct ChiefComposerFieldSurfaceTests {
    @Test func theConversationsFieldIsGlassToTwoLinesAndDrawsATallerDraftOverDark() {
        let controller = ConversationViewController(store: ConversationStore(backend: SurfaceQuietBackend()))
        defer { controller.store.stop() }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        controller.view.layoutIfNeeded()
        Self.expectSurface(controller.composer, layout: controller.view, dark: true)
    }

    @Test func theConversationsFieldKeepsTheGlassOverLight() {
        let controller = ConversationViewController(store: ConversationStore(backend: SurfaceQuietBackend()))
        defer { controller.store.stop() }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.overrideUserInterfaceStyle = .light
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        controller.view.layoutIfNeeded()
        Self.expectSurface(controller.composer, layout: controller.view, dark: false)
    }

    @Test func newMessagesFieldDrawsATallDraftOverDarkAndKeepsTheGlassOverLight() {
        for dark in [true, false] {
            let compose = NewMessageScrollEdgeTests.sheet(chiefs: 4)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            window.overrideUserInterfaceStyle = dark ? .dark : .light
            window.rootViewController = compose.makeSheet()
            window.isHidden = false
            window.layoutIfNeeded()
            compose.view.layoutIfNeeded()
            Self.expectSurface(compose.composer, layout: compose.view, dark: dark)
            window.isHidden = true
        }
    }

    /// An appearance change swaps the look in place: the same text view, still in the field, with
    /// its draft; the glass comes back over light and goes again over dark.
    @Test func anAppearanceChangeSwapsTheLookInPlace() async throws {
        let controller = ConversationViewController(store: ConversationStore(backend: SurfaceQuietBackend()))
        defer { controller.store.stop() }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        let composer = controller.composer
        composer.text = "one\ntwo\nthree"
        controller.view.layoutIfNeeded()
        let textView = composer.textView
        for style in [UIUserInterfaceStyle.light, .dark, .light, .dark] {
            window.overrideUserInterfaceStyle = style
            // A window's new style reaches its views on UIKit's next trait pass, not at once: the
            // first run read the composer still dark right after the window went light.
            try await waitUntil("the composer to take the window's \(style == .dark ? "dark" : "light") style") {
                window.updateTraitsIfNeeded()
                return composer.traitCollection.userInterfaceStyle == style
            }
            controller.view.layoutIfNeeded()
            Self.expectLook(composer, dark: style == .dark, tall: true)
            #expect(composer.textView === textView && textView.isDescendant(of: composer.fieldGlass.contentView))
            #expect(composer.text == "one\ntwo\nthree")
        }
        composer.text = ""
    }

    /// The transcript runs under the composer, and Messages' field is glass: a message behind it
    /// shows through. The drawn look is the glass over the plain background and shows nothing
    /// through, so a reader up in history saw an opaque box over the messages under it (a phone on
    /// iOS 26, 2026-12-09: "the composer bar here doesn't seem glassy anymore"). With messages
    /// behind the field it is the system's glass, on every system; back on the newest message, with
    /// the plain background behind it, iOS 26 draws a tall draft's one-line look again. A draft of
    /// one line is the system's glass in both places: nothing to swap, so its rim never changes.
    @Test(.timeLimit(.minutes(1))) func theFieldIsGlassWhileMessagesAreBehindIt() async throws {
        let messages = (1...60).map {
            ConversationMessage(id: "m\($0)", seq: $0, clientMessageID: nil, senderID: "chief", sentAt: Date(timeIntervalSince1970: Double($0)),
                                text: "Message \($0), long enough to fill a bubble and scroll the transcript.")
        }
        let store = ConversationStore(backend: SurfaceQuietBackend(messages: messages))
        let controller = ConversationViewController(store: store)
        defer { store.stop() }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.overrideUserInterfaceStyle = .dark
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        controller.beginAppearanceTransition(true, animated: false)
        controller.endAppearanceTransition()
        // Not in front for the theme once this test is over (other suites read the theme's size).
        defer { ConversationThemeOwners.disappeared(controller) }
        store.apply(.connected(info: .init(id: "chief", title: "Chief", kind: .group, participants: []), meID: "me", lagged: false))
        try await waitUntil("the messages to show") {
            controller.view.layoutIfNeeded()
            return store.hasLoadedNewest && controller.collectionView.contentSize.height > 874
        }
        let composer = controller.composer, transcript = controller.collectionView
        let textView = composer.textView

        // One line: the system's glass on the newest message, a few points up, and back.
        composer.text = "a draft"
        controller.view.layoutIfNeeded()
        for up in [0, 18, 300, 0] as [CGFloat] {
            transcript.setContentOffset(CGPoint(x: 0, y: controller.bottomOffset.y - up), animated: false)
            controller.view.layoutIfNeeded()
            #expect(composer.messagesAreBehindField == (up > 0), "\(up) pt up")
            Self.expectLook(composer, dark: true, tall: false)
        }

        // A tall draft. On the newest message: the content ends above the field.
        let draft = "a draft\nof\nfour\nlines"
        composer.text = draft
        controller.view.layoutIfNeeded()
        transcript.setContentOffset(controller.bottomOffset, animated: false)
        controller.view.layoutIfNeeded()
        #expect(!composer.messagesAreBehindField)
        Self.expectLook(composer, dark: true, tall: true)

        // Up in history: messages pass behind the field, and it is glass.
        transcript.setContentOffset(CGPoint(x: 0, y: controller.bottomOffset.y - 300), animated: false)
        #expect(composer.messagesAreBehindField)
        #expect(composer.fieldSurface.look == nil && composer.fieldSurface.isHidden, "nothing drawn over the messages")
        if #available(iOS 26.0, *) {
            #expect(composer.fieldGlass.effect is UIGlassEffect, "the system's glass")
        }
        // The same field, with its draft.
        #expect(composer.textView === textView && textView.isDescendant(of: composer.fieldGlass.contentView))
        #expect(composer.text == draft)

        // Back on the newest message: the plain background again.
        transcript.setContentOffset(controller.bottomOffset, animated: false)
        #expect(!composer.messagesAreBehindField)
        Self.expectLook(composer, dark: true, tall: true)
        composer.text = ""
    }

    /// Increase Contrast turns the one-line glass opaque (fill 20, rims 48, 41, 33): the drawn field
    /// (a tall draft) does the same, and a one-line field is that glass.
    @Test func increaseContrastDrawsTheOpaqueLook() {
        guard #available(iOS 26.0, *) else { return }
        let controller = ConversationViewController(store: ConversationStore(backend: SurfaceQuietBackend()))
        defer { controller.store.stop() }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.overrideUserInterfaceStyle = .dark
        window.traitOverrides.accessibilityContrast = .high
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        controller.view.layoutIfNeeded()
        let composer = controller.composer
        #expect(composer.fieldSurface.look == nil, "one line: the system's glass")
        composer.text = "a draft\nof\nfour\nlines"
        controller.view.layoutIfNeeded()
        composer.layoutIfNeeded()
        if #available(iOS 27.0, *) {
            #expect(composer.fieldSurface.look == nil)
        } else {
            #expect(composer.fieldSurface.look == ComposerFieldLook.glass26Opaque)
        }
        composer.text = ""
    }

    /// A finger on the field lights it as on the terminal's field. Where the field keeps the system's
    /// glass (iOS 27, a light background) that glass is interactive; on iOS 26 over dark the drawn
    /// surface takes the finger from the field's touch watcher: its light follows it and the surface
    /// grows 1.6 pt a side (not with Reduce Motion), and both settle when it lifts.
    @Test func aFingerLightsTheField() {
        // Dark with a tall draft: the drawn surface on iOS 26. Dark at one line and light: the glass.
        for (dark, draft) in [(true, "a draft\nof\nfour\nlines"), (true, ""), (false, "")] {
            let controller = ConversationViewController(store: ConversationStore(backend: SurfaceQuietBackend()))
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            window.overrideUserInterfaceStyle = dark ? .dark : .light
            window.rootViewController = controller
            window.isHidden = false
            controller.view.layoutIfNeeded()
            let composer = controller.composer
            composer.text = draft
            controller.view.layoutIfNeeded()
            composer.layoutIfNeeded()
            if #available(iOS 27.0, *) {
                #expect(composer.fieldSurface.look == nil, "iOS 27: the system's glass")
            } else if #available(iOS 26.0, *), dark {
                #expect((composer.fieldSurface.look != nil) == !draft.isEmpty, "iOS 26 over dark: only the tall draft is drawn")
            }
            let watcher = composer.fieldPressWatcher
            #expect(composer.fieldGlass.gestureRecognizers?.contains { $0 === watcher } == true, "the field watches its touches")
            #expect(!watcher.cancelsTouchesInView && !watcher.delaysTouchesBegan && !watcher.delaysTouchesEnded,
                    "the watcher takes no touch from the field")
            let field = composer.fieldGlass.frame
            let scale = composer.traitCollection.displayScale
            let drawn = composer.fieldSurface.look != nil
            if #available(iOS 26.0, *), !drawn {
                #expect((composer.fieldGlass.effect as? UIGlassEffect)?.isInteractive == true,
                        "\(dark ? "dark" : "light"): the field's glass lights under a finger, as the terminal's does")
            }
            composer.fieldSurface.touch(at: CGPoint(x: 120, y: 18))
            #expect(composer.fieldSurface.press.isDown && composer.fieldSurface.press.point == CGPoint(x: 120, y: 18))
            #expect(composer.fieldSurface.press.touches == 1)
            let grows = drawn && !UIAccessibility.isReduceMotionEnabled
            #expect(composer.fieldSurface.isGrown == grows)
            let grown = ComposerFieldSurfaceView.pixelAligned(field.insetBy(dx: -ComposerFieldLook.touchGrow, dy: -ComposerFieldLook.touchGrow), scale: scale)
            // UIKit keeps a frame as center and bounds, so it reads back within a rounding error of what was set.
            #expect(Self.same(composer.fieldSurface.frame, grows ? grown : ComposerFieldSurfaceView.pixelAligned(field, scale: scale)),
                    "under a finger the drawn surface stands out by \(ComposerFieldLook.touchGrow) pt: \(composer.fieldSurface.frame) on \(field)")
            // A relayout while the finger is down keeps it grown.
            composer.setNeedsLayout()
            composer.layoutIfNeeded()
            #expect(composer.fieldSurface.isGrown == grows)
            // UIKit resets the watcher once the finger lifts: the light and the grow end.
            watcher.reset()
            #expect(!composer.fieldSurface.press.isDown && !composer.fieldSurface.isGrown)
            #expect(Self.same(composer.fieldSurface.frame, ComposerFieldSurfaceView.pixelAligned(field, scale: scale)))
            composer.text = ""
            window.isHidden = true
            controller.store.stop()
        }
    }

    /// The views laid over the field's glass (placeholder, microphone, send) follow its edges as the
    /// interactive glass grows: the leading and top edge for the placeholder, the trailing and bottom one
    /// for the others; a glass at rest moves nothing.
    @Test func theViewsOverTheGlassFollowItsEdges() {
        let model = CGRect(x: 72, y: 554, width: 318, height: 40)
        let grown = ComposerGlassFollow.Edges(model: model, shown: model.insetBy(dx: -7.8, dy: -1.2))
        #expect(abs(grown.leading + 7.8) < 1e-9 && abs(grown.trailing - 7.8) < 1e-9)
        #expect(abs(grown.top + 1.2) < 1e-9 && abs(grown.bottom - 1.2) < 1e-9)
        #expect(!grown.isZero)
        #expect(ComposerGlassFollow.Edges(model: model, shown: model).isZero)
        #expect(ComposerGlassFollow.Edges(model: model, shown: model.offsetBy(dx: 0.004, dy: 0)).isZero)

        // At rest a layout puts every view over the glass where it was, and the follower runs only from
        // a touch.
        let controller = ConversationViewController(store: ConversationStore(backend: SurfaceQuietBackend()))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.isHidden = false
        controller.view.layoutIfNeeded()
        let composer = controller.composer
        composer.layoutIfNeeded()
        let placeholder = composer.placeholder.frame
        #expect(!composer.glassFollow.isRunning)
        composer.setNeedsLayout()
        composer.layoutIfNeeded()
        #expect(composer.placeholder.frame == placeholder)
        // A held finger keeps it following (the glass may grow late in a still hold); after the lift it
        // stops once the glass has been at rest for 30 frames (half a second at 60 Hz).
        composer.glassFollow.start(held: true)
        defer { composer.glassFollow.stop() }
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        #expect(composer.glassFollow.isRunning, "the follower stopped under a held finger")
        composer.glassFollow.start(held: false)
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        #expect(!composer.glassFollow.isRunning, "the follower runs on after the lift with the glass at rest")
        #expect(composer.placeholder.frame == placeholder)
        window.isHidden = true
        controller.store.stop()
    }

    /// A composer laid out in a window of the test host's scene, its first frame committed, so its
    /// layers have a presentation. Light, so the field keeps the system's interactive glass (the one that
    /// grows) on iOS 26 too.
    @MainActor
    private func committedComposer() throws -> (ConversationViewController, UIWindow, ConversationComposerView) {
        let controller = ConversationViewController(store: ConversationStore(backend: SurfaceQuietBackend()))
        let scene = UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: .zero)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.overrideUserInterfaceStyle = .light
        window.rootViewController = controller
        window.isHidden = false
        controller.view.layoutIfNeeded()
        let composer = controller.composer
        composer.layoutIfNeeded()
        settle()
        composer.updateFieldSurface()
        composer.layoutIfNeeded()
        settle()
        try #require(composer.fieldGlass.effect != nil, "the field keeps the system's glass in light")
        try #require(composer.layer.presentation() != nil && composer.fieldGlass.contentView.layer.presentation() != nil,
                     "the composer's layers have a presentation")
        return (controller, window, composer)
    }

    /// Commits what changed and lets a frame go by: a presentation read right after a flush that added
    /// an animation can still be the one from before it.
    @MainActor
    private func settle() {
        CATransaction.flush()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    @MainActor
    private func close(_ controller: ConversationViewController, _ window: UIWindow) {
        removeAnimations(controller.composer)
        controller.composer.glassFollow.stop()
        window.isHidden = true
        controller.store.stop()
    }

    /// Where the views over the glass are: the placeholder's and microphone's frames, the send button's center.
    @MainActor
    private func overGlass(_ composer: ConversationComposerView) -> [CGRect] {
        [composer.placeholder.frame, composer.micButton.frame,
         CGRect(origin: composer.sendButton.center, size: .zero)]
    }

    /// `frames` (as `overGlass`) out by a grow: the placeholder to the leading side, the others to the trailing.
    private func grown(_ frames: [CGRect], by out: CGFloat) -> [CGRect] {
        [frames[0].offsetBy(dx: -out, dy: 0), frames[1].offsetBy(dx: out, dy: 0), frames[2].offsetBy(dx: out, dy: 0)]
    }

    private func expectSame(_ now: [CGRect], _ want: [CGRect], _ what: String, sourceLocation: SourceLocation = #_sourceLocation) {
        for (view, (a, b)) in zip(["placeholder", "microphone", "send"], zip(now, want)) {
            #expect(Self.same(a, b), "\(what): the \(view) is at \(a), want \(b)", sourceLocation: sourceLocation)
        }
    }

    /// Ends every animation in `view` and its subviews.
    @MainActor
    private func removeAnimations(_ view: UIView) {
        view.layer.removeAllAnimations()
        view.subviews.forEach(removeAnimations)
    }

    /// The glass's content `out` pt out on each side, in an additive animation, as iOS 27.2's interactive
    /// glass under a finger (about 7.8 pt).
    @MainActor
    private func grow(_ composer: ConversationComposerView, by out: CGFloat) {
        let grow = CABasicAnimation(keyPath: "bounds.size.width")
        grow.isAdditive = true
        grow.fromValue = 2 * out
        grow.toValue = 2 * out
        grow.duration = 100
        composer.fieldGlass.contentView.layer.add(grow, forKey: "grow")
    }

    /// The views over the glass go with its grow: the placeholder with the content's leading edge, the
    /// microphone and send button with its trailing one; in a layout animation as well, by the grow alone.
    @Test func theViewsOverTheGlassGoWithItsGrow() throws {
        let (controller, window, composer) = try committedComposer()
        defer { close(controller, window) }
        let rest = overGlass(composer)
        grow(composer, by: 7.8)
        settle()
        #expect(composer.followGlassEdges(), "a grown glass stands out")
        expectSame(overGlass(composer), grown(rest, by: 7.8), "grown 7.8 pt")

        UIView.animate(withDuration: 100) {
            composer.frame.size.height += 30
            composer.layoutIfNeeded()
        }
        settle()
        // Where the last layout put them (the controller's own layout in that frame may have put the
        // composer back), the field and they still 30 pt in flight.
        let laidOut = overGlass(composer)
        _ = composer.followGlassEdges()
        expectSame(overGlass(composer), laidOut, "grown, in a layout animation")
    }

    /// The drawn surface (iOS 26 over dark) grows behind the views over the field, not under them: with
    /// the system's glass off, whatever its content shows, they stay where layout lays them.
    @Test func theDrawnSurfaceLeavesTheViewsOverTheFieldAtRest() throws {
        let (controller, window, composer) = try committedComposer()
        defer { close(controller, window) }
        let rest = overGlass(composer)
        let effect = composer.fieldGlass.effect
        composer.fieldGlass.effect = nil
        defer { composer.fieldGlass.effect = effect }
        grow(composer, by: 7.8)
        settle()
        #expect(!composer.followGlassEdges(), "the drawn surface's field never stands out to the follower")
        #expect(overGlass(composer) == rest)
    }

    /// The glass's own layer grows (its bounds out 7.8 pt each side) while its content keeps its size and
    /// moves with the glass's origin: the placeholder goes with the content's leading edge, where the text
    /// goes, and the microphone and send button with the glass's trailing edge, out, not in.
    @Test func theViewsOverTheGlassGoWithTheGlassLayersGrow() throws {
        let (controller, window, composer) = try committedComposer()
        defer { close(controller, window) }
        let rest = overGlass(composer)
        let grow = CABasicAnimation(keyPath: "bounds.size.width")
        grow.isAdditive = true
        grow.fromValue = 15.6
        grow.toValue = 15.6
        grow.duration = 100
        composer.fieldGlass.layer.add(grow, forKey: "grow")
        settle()
        #expect(composer.followGlassEdges(), "a grown glass stands out")
        expectSame(overGlass(composer), grown(rest, by: 7.8), "the glass's layer grown 7.8 pt")
    }

    /// A keyboard, line or audio-stage animation moves the field and the views over its glass in one
    /// layout, together. A frame of the follower in such an animation leaves them on the frames that
    /// layout gave them, not moved a second time (the field 30 pt lower, in flight: the placeholder went
    /// 30 pt further up).
    @Test func aLayoutAnimationIsNotFollowedTwice() throws {
        let (controller, window, composer) = try committedComposer()
        defer { close(controller, window) }
        UIView.animate(withDuration: 100) {
            composer.frame.size.height += 30
            composer.layoutIfNeeded()
        }
        settle()
        // Where the last layout put them (the controller's own layout in that frame may have put the
        // composer back); the field is still 30 pt in flight.
        let laidOut = overGlass(composer)
        let content = composer.fieldGlass.contentView
        let moving = try #require(content.layer.presentation()), root = try #require(composer.layer.presentation())
        let shownTop = moving.convert(moving.bounds, to: root).minY
        let modelTop = content.convert(content.bounds, to: composer).minY
        #expect(abs(shownTop - modelTop) > 20, "the field shows where it was while the animation runs (\(shownTop) vs \(modelTop))")
        _ = composer.followGlassEdges()
        #expect(overGlass(composer) == laidOut, "in flight, a frame of the follower moved the views over the glass: \(overGlass(composer)) from \(laidOut)")
    }

    /// The shelf closing on the last photo's removal collapses the field around the placeholder, which
    /// stays put (the field's top comes down as far as the text's top inside it goes up). A frame of the
    /// follower then takes none of the field's motion for the glass's grow.
    @Test func aShelfAnimationIsNotTakenForTheGrow() throws {
        let (controller, window, composer) = try committedComposer()
        defer { close(controller, window) }
        let photo = ComposerAttachment(image: UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { _ in },
                                       data: Data([0]), mimeType: "image/png")
        composer.addAttachment(photo)
        controller.view.layoutIfNeeded()
        composer.layoutIfNeeded()
        removeAnimations(composer)
        settle()
        grow(composer, by: 7.8)
        settle()
        _ = composer.followGlassEdges()
        composer.removeAttachment(id: photo.id)
        settle()
        let laidOut = overGlass(composer)
        let content = composer.fieldGlass.contentView
        let moving = try #require(content.layer.presentation()), root = try #require(composer.layer.presentation())
        let label = composer.placeholder.layer
        let fieldInFlight = moving.convert(moving.bounds, to: root).minY - content.convert(content.bounds, to: composer).minY
        let labelInFlight = (label.presentation()?.position.y ?? label.position.y) - label.position.y
        #expect(abs(fieldInFlight - labelInFlight) > 20,
                "the field's top and the placeholder part by the shelf's height while it closes (\(fieldInFlight), \(labelInFlight))")
        _ = composer.followGlassEdges()
        expectSame(overGlass(composer), laidOut, "grown, while the shelf closes")
    }

    /// A layout while the follower runs (a new line, a paste, Dynamic Type) lays the views over the glass
    /// on the new frames, out by the grow last measured: their place is not read from a presentation the
    /// layout has not committed yet.
    @Test func aLayoutWhileFollowingKeepsTheNewFrames() throws {
        let (controller, window, composer) = try committedComposer()
        defer { close(controller, window) }
        composer.frame.size.height += 30
        composer.layoutIfNeeded()
        let taller = overGlass(composer)
        composer.frame.size.height -= 30
        composer.layoutIfNeeded()
        settle()
        grow(composer, by: 7.8)
        settle()
        composer.glassFollow.start(held: true)
        #expect(composer.followGlassEdges(), "a grown glass stands out")
        composer.frame.size.height += 30
        composer.layoutIfNeeded()
        expectSame(overGlass(composer), grown(taller, by: 7.8), "laid out taller while following")
    }

    /// The glass a hair from rest (under a hundredth of a point) is at rest: the views over it land on
    /// their resting frames to the bit, so the resting look is the base's, not text resampled 0.004 pt off.
    @Test func theViewsOverTheGlassLandExactlyAtRest() throws {
        let (controller, window, composer) = try committedComposer()
        defer { close(controller, window) }
        let rest = overGlass(composer)
        let nudge = CABasicAnimation(keyPath: "position.x")
        nudge.isAdditive = true
        nudge.fromValue = -0.004
        nudge.toValue = -0.004
        nudge.duration = 100
        composer.fieldGlass.contentView.layer.add(nudge, forKey: "nudge")
        settle()
        #expect(!composer.followGlassEdges(), "0.004 pt from rest is rest")
        #expect(overGlass(composer) == rest, "the views over the glass are a hair off rest: \(overGlass(composer)) for \(rest)")
    }

    /// Two frames equal within a thousandth of a point (far under a 3x pixel's third).
    static func same(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX - b.minX) < 0.001 && abs(a.minY - b.minY) < 0.001 && abs(a.width - b.width) < 0.001 && abs(a.height - b.height) < 0.001
    }

    /// The drawn rings are a pixel each, so the surface's edges sit on the pixel grid.
    @Test func theSurfaceSitsOnThePixelGrid() {
        let aligned = ComposerFieldSurfaceView.pixelAligned(CGRect(x: 72, y: 554.712890625, width: 316, height: 40.57421875), scale: 3)
        // 554.7129 pt is pixel 1664.14 at 3x, the bottom 595.2871 pt pixel 1785.86.
        #expect(aligned.minX == 72 && aligned.width == 316)
        #expect(abs(aligned.minY * 3 - 1664) < 0.0001 && abs(aligned.maxY * 3 - 1786) < 0.0001, "\(aligned)")
        let surface = ComposerFieldSurfaceView()
        surface.look = ComposerFieldLook.glass26(over: .black)
        surface.follow(CGRect(x: 10, y: 20.2, width: 300, height: 100.5), cornerRadius: 20)
        #expect(surface.cornerRadius == 20)
        #expect(!surface.isHidden && !surface.isUserInteractionEnabled)
        surface.look = nil
        #expect(surface.isHidden, "no look: nothing drawn")
    }

    /// The look for `composer`'s background, system and draft: drawn (glass off) on iOS 26 over dark
    /// for a `tall` draft (three lines and more), else the system's glass and nothing drawn.
    static func expectLook(_ composer: ConversationComposerView, dark: Bool, tall: Bool) {
        composer.updateTraitsIfNeeded()
        let backing = ConversationTheme.background.resolvedColor(with: composer.traitCollection)
        var white: CGFloat = 0, alpha: CGFloat = 0
        _ = backing.getWhite(&white, alpha: &alpha)
        #expect(dark ? white < 0.2 : white > 0.9, "the background behind the field: \(backing)")
        guard #available(iOS 26.0, *) else {
            #expect(composer.fieldSurface.look == nil && composer.fieldSurface.isHidden)
            return
        }
        if #unavailable(iOS 27.0), dark, tall {
            #expect(composer.fieldSurface.look != nil)
            #expect(composer.fieldSurface.look == ComposerFieldLook.glass26(over: backing), "the one-line glass over \(backing)")
            #expect(!composer.fieldSurface.isHidden)
            #expect(composer.fieldGlass.effect == nil, "the glass is off while the field draws its look")
        } else {
            #expect(composer.fieldSurface.look == nil && composer.fieldSurface.isHidden)
            #expect(composer.fieldGlass.effect is UIGlassEffect, "the system's glass")
            #expect((composer.fieldGlass.effect as? UIGlassEffect)?.isInteractive == true, "interactive glass, as the terminal's field")
        }
    }

    /// The look, and the drawn surface over the field's frame and corners at every draft length: empty,
    /// one line, two, three, six and sixteen, then back to two and to none (a draft that shrinks is the
    /// system's glass again).
    static func expectSurface(_ composer: ConversationComposerView, layout: UIView, dark: Bool) {
        for lines in [0, 1, 2, 3, 6, 16, 2, 0] {
            composer.text = (0..<lines).map { "line \($0 + 1)" }.joined(separator: "\n")
            layout.setNeedsLayout()
            layout.layoutIfNeeded()
            composer.layoutIfNeeded()
            // Two lines are under the height the glass keeps one look at, three are over it.
            #expect((composer.fieldGlass.frame.height > ConversationComposerBacking.steadyGlassHeight) == (lines >= 3),
                    "\(lines) lines: the field is \(composer.fieldGlass.frame.height) pt tall")
            expectLook(composer, dark: dark, tall: lines >= 3)
            #expect(composer.fieldSurface.superview === composer.fieldGlass.superview)
            // On the field, its edges on the pixel grid (within half a pixel of the field's).
            let surface = composer.fieldSurface.frame, field = composer.fieldGlass.frame
            let pixel = 1 / composer.traitCollection.displayScale
            #expect(abs(surface.minX - field.minX) <= pixel / 2 + 0.001 && abs(surface.minY - field.minY) <= pixel / 2 + 0.001
                    && abs(surface.maxX - field.maxX) <= pixel / 2 + 0.001 && abs(surface.maxY - field.maxY) <= pixel / 2 + 0.001,
                    "\(lines) lines: the surface \(surface) on the field \(field)")
            #expect(Self.same(surface, ComposerFieldSurfaceView.pixelAligned(field, scale: composer.traitCollection.displayScale)))
            #expect(composer.fieldSurface.cornerRadius == composer.fieldGlass.layer.cornerRadius)
            if let surface = composer.fieldSurface.superview?.subviews.firstIndex(of: composer.fieldSurface),
               let glass = composer.fieldGlass.superview?.subviews.firstIndex(of: composer.fieldGlass) {
                #expect(surface < glass, "the surface is behind the field's content")
            }
            #expect(!composer.fieldSurface.isUserInteractionEnabled, "the surface takes no touch from the field")
        }
        composer.text = ""
    }
}

private final class SurfaceQuietBackend: ConversationBackend, Sendable {
    let messages: [ConversationMessage]
    init(messages: [ConversationMessage] = []) { self.messages = messages }
    func events() -> AsyncStream<ConversationBackendEvent> { AsyncStream { $0.finish() } }
    func history(beforeSeq: Int?, limit: Int) async throws -> ConversationHistoryPage {
        .init(messages: messages, hasMore: false)
    }
    private var unsupported: ConversationBackendError { .init(code: -1, message: "No writes in surface tests") }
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
