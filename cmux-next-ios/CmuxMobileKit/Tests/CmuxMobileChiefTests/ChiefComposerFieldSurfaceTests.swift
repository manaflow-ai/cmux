#if os(iOS)
import CmuxMobileSupport
import Foundation
import Testing
import UIKit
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

    /// The transcript runs under the composer, and Messages' field is glass: a message behind it
    /// shows through. The drawn look is the glass over the plain background and shows nothing
    /// through, so a reader up in history saw an opaque box over the messages under it (a phone on
    /// iOS 26, 2026-12-09: "the composer bar here doesn't seem glassy anymore"). With messages
    /// behind the field it is the system's glass, on every system; back on the newest message, with
    /// the plain background behind it, iOS 26 draws the one-line look again.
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
        composer.text = "a draft"
        controller.view.layoutIfNeeded()

        // On the newest message: the content ends above the field.
        transcript.setContentOffset(controller.bottomOffset, animated: false)
        controller.view.layoutIfNeeded()
        #expect(!composer.messagesAreBehindField)
        Self.expectLook(composer, dark: true)

        // Up in history: messages pass behind the field, and it is glass.
        transcript.setContentOffset(CGPoint(x: 0, y: controller.bottomOffset.y - 300), animated: false)
        #expect(composer.messagesAreBehindField)
        #expect(composer.fieldSurface.look == nil && composer.fieldSurface.isHidden, "nothing drawn over the messages")
        if #available(iOS 26.0, *) {
            #expect(composer.fieldGlass.effect is UIGlassEffect, "the system's glass")
        }
        // The same field, with its draft.
        #expect(composer.textView === textView && textView.isDescendant(of: composer.fieldGlass.contentView))
        #expect(composer.text == "a draft")

        // Back on the newest message: the plain background again.
        transcript.setContentOffset(controller.bottomOffset, animated: false)
        #expect(!composer.messagesAreBehindField)
        Self.expectLook(composer, dark: true)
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
