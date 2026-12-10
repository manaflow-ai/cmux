#if os(iOS)
import CmuxMobileSupport
import Foundation
import Testing
import UIKit
import UIKit.UIGestureRecognizerSubclass
@testable import CmuxConversationCore
@testable import CmuxConversationUI

/// Chief's and New Message's message box (one `ConversationComposerView`) on iOS 26: Liquid Glass
/// draws a shape by its own height, and the field read fill 19 and rim 46-47 at one line, 28 and
/// 58-60 at three, 16 and 54-55 from about nine on (iOS 26.5, over black). Over a dark background
/// the field now draws the one-line glass's look itself (`fieldSurface`, the shared
/// `ComposerFieldLook` the terminal's field draws too) with its glass off, at every height; over a
/// light background, and on iOS 27, it keeps the system's glass. ComposerTallRimUITests reads the
/// pixels at every line.
@MainActor
@Suite(.serialized)
struct ChiefComposerFieldSurfaceTests {
    @Test func theConversationsFieldDrawsTheOneLineLookOverDark() {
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

    @Test func newMessagesFieldDrawsOverDarkAndKeepsTheGlassOverLight() {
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
            Self.expectLook(composer, dark: style == .dark)
            #expect(composer.textView === textView && textView.isDescendant(of: composer.fieldGlass.contentView))
            #expect(composer.text == "one\ntwo\nthree")
        }
        composer.text = ""
    }

    /// Increase Contrast turns the one-line glass opaque (fill 20, rims 48, 41, 33): the drawn field
    /// does the same.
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
        if #available(iOS 27.0, *) {
            #expect(composer.fieldSurface.look == nil)
        } else {
            #expect(composer.fieldSurface.look == ComposerFieldLook.glass26Opaque)
        }
    }

    /// A finger on the field lights it as on the terminal's field. Where the field keeps the system's
    /// glass (iOS 27, a light background) that glass is interactive; on iOS 26 over dark the drawn
    /// surface takes the finger from the field's touch watcher: its light follows it and the surface
    /// grows 1.6 pt a side (not with Reduce Motion), and both settle when it lifts.
    @Test func aFingerLightsTheField() {
        for dark in [true, false] {
            let controller = ConversationViewController(store: ConversationStore(backend: SurfaceQuietBackend()))
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            window.overrideUserInterfaceStyle = dark ? .dark : .light
            window.rootViewController = controller
            window.isHidden = false
            controller.view.layoutIfNeeded()
            let composer = controller.composer
            composer.layoutIfNeeded()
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
        composer.glassFollow.start()
        #expect(composer.glassFollow.isRunning)
        composer.glassFollow.stop()
        #expect(!composer.glassFollow.isRunning)
        window.isHidden = true
        controller.store.stop()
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

    /// The look for `composer`'s background and system: drawn (glass off) on iOS 26 over dark, else
    /// the system's glass and nothing drawn.
    static func expectLook(_ composer: ConversationComposerView, dark: Bool) {
        composer.updateTraitsIfNeeded()
        let backing = ConversationTheme.background.resolvedColor(with: composer.traitCollection)
        var white: CGFloat = 0, alpha: CGFloat = 0
        _ = backing.getWhite(&white, alpha: &alpha)
        #expect(dark ? white < 0.2 : white > 0.9, "the background behind the field: \(backing)")
        guard #available(iOS 26.0, *) else {
            #expect(composer.fieldSurface.look == nil && composer.fieldSurface.isHidden)
            return
        }
        if #unavailable(iOS 27.0), dark {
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
    /// one line, three, six and sixteen.
    static func expectSurface(_ composer: ConversationComposerView, layout: UIView, dark: Bool) {
        for lines in [0, 1, 3, 6, 16] {
            composer.text = (0..<lines).map { "line \($0 + 1)" }.joined(separator: "\n")
            layout.setNeedsLayout()
            layout.layoutIfNeeded()
            composer.layoutIfNeeded()
            expectLook(composer, dark: dark)
            #expect(composer.fieldSurface.superview === composer.fieldGlass.superview)
            // On the field, its edges on the pixel grid (within half a pixel of the field's).
            let surface = composer.fieldSurface.frame, field = composer.fieldGlass.frame
            let pixel = 1 / composer.traitCollection.displayScale
            #expect(abs(surface.minX - field.minX) <= pixel / 2 + 0.001 && abs(surface.minY - field.minY) <= pixel / 2 + 0.001
                    && abs(surface.maxX - field.maxX) <= pixel / 2 + 0.001 && abs(surface.maxY - field.maxY) <= pixel / 2 + 0.001,
                    "\(lines) lines: the surface \(surface) on the field \(field)")
            #expect(surface == ComposerFieldSurfaceView.pixelAligned(field, scale: composer.traitCollection.displayScale))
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
    func events() -> AsyncStream<ConversationBackendEvent> { AsyncStream { $0.finish() } }
    func history(beforeSeq: Int?, limit: Int) async throws -> ConversationHistoryPage {
        .init(messages: [], hasMore: false)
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
