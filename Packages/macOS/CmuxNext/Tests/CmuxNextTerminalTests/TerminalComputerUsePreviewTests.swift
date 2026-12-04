import AppKit
@testable import CmuxNextTerminal
import ImageIO
import Testing
import UniformTypeIdentifiers

/// Computer Use's live preview card in a terminal pane: it shows a running card's frame, enlarges on
/// a click and back, hides on close (telling the App the session), and sits at the pane's
/// top-trailing corner. Before, a terminal pane had no preview at all.
@MainActor
struct TerminalComputerUsePreviewTests {
    /// A 40x25 JPEG frame as the worker sends it.
    static let frame: String = {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: 40, height: 25, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 40, height: 25))
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return "data:image/jpeg;base64," + (data as Data).base64EncodedString()
    }()

    static func card(done: Bool = false, session: String = "terminal:t1:42") -> TerminalComputerUsePreview.Card {
        TerminalComputerUsePreview.Card(session: session, app: "Calculator", done: done, frame: frame,
                                        pointer: CGPoint(x: 0.5, y: 0.25), clicks: 2)
    }

    @Test func aCardDecodesFromTheWorkersLine() throws {
        let json: [String: Any] = ["session": "terminal:t1:42", "label": "Claude Code", "app": "Calculator", "done": false,
                                   "frame": Self.frame, "pointer": ["x": 0.5, "y": 0.25, "click": 3, "windowWidth": 400]]
        let card = try #require(TerminalComputerUsePreview.Card(json: json))
        #expect(card.app == "Calculator" && !card.done && card.pointer == CGPoint(x: 0.5, y: 0.25) && card.clicks == 3)
        #expect(card.windowWidth == 400)
        #expect(TerminalComputerUsePreview.Card(json: ["session": "s", "frame": "https://example.com/x.jpg"]) == nil)
        #expect(TerminalComputerUsePreview.image(fromDataURL: Self.frame)?.width == 40)
    }

    @Test func aCardShowsOnceItsFrameDecodedEnlargesAndCloses() async throws {
        let host = TerminalHostView()
        host.frame = CGRect(x: 0, y: 0, width: 1000, height: 700)
        let card = TerminalComputerUsePreview()
        host.computerUsePreview = card
        var closed: [String] = []
        card.onClose = { closed.append($0) }
        card.show(Self.card())
        // The frame decodes off the main thread; the card shows once it has.
        for _ in 0..<200 where card.isHidden { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!card.isHidden)
        host.layoutSubtreeIfNeeded()
        // Small: 28% of the 1000 pt pane (the chat's --cu-preview-small), 40x25 at 280 wide.
        #expect(card.frame.width == 280)
        #expect(abs(card.frame.height - 175) <= 1)
        #expect(card.frame.maxY > host.bounds.height - 40 && card.frame.maxX > host.bounds.width - 60) // top-trailing
        card.toggleExpanded()
        host.layoutSubtreeIfNeeded()
        #expect(card.frame.width == 600, "enlarged: 60% of the pane's width (its height allows 672)")
        card.toggleExpanded()
        host.layoutSubtreeIfNeeded()
        #expect(card.frame.width == 280)
        // Done keeps the frame; a new session's card starts small.
        card.toggleExpanded()
        card.show(Self.card(done: true))
        #expect(card.expanded && !card.isHidden)
        card.show(Self.card(session: "terminal:t1:43"))
        #expect(!card.expanded)
        // Gone (the window closed, the preview turned off).
        card.show(nil)
        #expect(card.isHidden && card.card == nil)
        #expect(closed.isEmpty)
    }

    /// A press on the card enlarges it at once: live, the release went elsewhere and the card never grew.
    @Test func aPressEnlargesTheCard() throws {
        let card = TerminalComputerUsePreview()
        card.show(Self.card())
        let press = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                    windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        card.mouseDown(with: press)
        #expect(card.expanded)
        card.mouseDown(with: press)
        #expect(!card.expanded)
    }

    /// Leo, 2026-11-22, asking for "the ability to drag it around and" hide it. The card sits at its
    /// place in the room the pane leaves around it, a drag's place is the inverse, and a move goes
    /// to the App with the session.
    @Test func aMovedCardSitsAtItsPlaceInsideThePane() throws {
        let card = TerminalComputerUsePreview()
        card.area = CGRect(x: 12, y: 12, width: 776, height: 576)
        card.movable = true
        var moves: [TerminalComputerUsePreview.Move] = []
        card.onMove = { session, move in
            #expect(session == "terminal:t1:42")
            moves.append(move)
        }
        card.show(Self.card())
        let size = CGSize(width: 180, height: 112)
        #expect(card.origin(for: size) == CGPoint(x: 608, y: 476), "a new card at the top-trailing corner")
        card.move(.init(x: 0, y: 1))
        #expect(card.origin(for: size) == CGPoint(x: 12, y: 12), "the bottom-leading corner, still inside")
        #expect(moves == [.init(x: 0, y: 1)])
        let middle = card.fractions(of: CGPoint(x: 12 + 298, y: 12 + 232), size: size)
        #expect(abs(middle.x - 0.5) < 0.001 && abs(middle.y - 0.5) < 0.001)
        let outside = card.fractions(of: CGPoint(x: -500, y: 5000), size: size)
        #expect(outside.x == 0 && outside.y == 0, "a drag past the edge stays inside")
    }

    /// The daemon keeps the place: a frame sent before it had the person's move keeps the move, the
    /// echo takes over, and a later place is the daemon's.
    @Test func theDaemonsPlaceTakesOverOnceItEchoesTheMove() {
        let card = TerminalComputerUsePreview()
        var shown = Self.card()
        shown.place = .init()
        card.show(shown)
        card.move(.init(x: 0.25))
        card.show(shown)
        #expect(card.place.x == 0.25, "the frame before the echo keeps the move")
        shown.place = .init(x: 0.25)
        card.show(shown)
        shown.place = .init(x: 0.75, y: 0.5)
        card.show(shown)
        #expect(card.place == .init(x: 0.75, y: 0.5))
        // A daemon that keeps none: the person's own move stays.
        card.move(.init(y: 1))
        var plain = Self.card()
        plain.place = nil
        card.show(plain)
        #expect(card.place.y == 1)
    }

    @Test func closeDismissesTheCardPermanentlyWithNoShowPreviewChip() throws {
        let card = TerminalComputerUsePreview()
        card.movable = true
        var closed: [String] = []
        card.onClose = { closed.append($0) }
        card.show(Self.card())
        card.perform(NSSelectorFromString("close"))
        #expect(card.isHidden && closed == ["terminal:t1:42"])
        // The daemon's hidden card stays completely dismissed with nothing in its place.
        var hidden = Self.card()
        hidden.hidden = true
        card.show(hidden)
        #expect(card.isHidden)
        #expect(TerminalComputerUsePreview.Card(json: ["session": "s", "frame": Self.frame, "hidden": true,
                                                       "place": ["x": 0, "y": 0.5, "size": "large"]])?.place == .init(x: 0, y: 0.5, size: .large))
    }

    @Test func expandButtonTogglesFloatingSizeAndNeverTakesOverThePane() {
        let card = TerminalComputerUsePreview()
        card.area = CGRect(x: 12, y: 12, width: 976, height: 500)
        card.movable = true
        var sizes: [TerminalComputerUsePreview.Size?] = []
        card.onMove = { _, move in sizes.append(move.size) }
        card.show(Self.card())
        card.toggleFull()
        #expect(card.expanded && !card.full && sizes == [.large])
        #expect(card.intrinsicContentSize.width <= card.paneWidth * TerminalComputerUsePreview.expandedShare)
        card.toggleExpanded()
        #expect(card.place.size == .small && sizes == [.large, .small])
    }

    @Test func manualEdgeResizePreservesAspectRatioAndClampsToArea() {
        let card = TerminalComputerUsePreview()
        card.area = CGRect(x: 12, y: 12, width: 776, height: 576)
        card.movable = true
        card.frame = CGRect(x: 200, y: 200, width: 200, height: 125)
        card.layout()
        #expect(card.resizeEdge(at: CGPoint(x: 198, y: 2)) == .se)
        #expect(card.resizeEdge(at: CGPoint(x: 100, y: 60)) == nil)
        let grown = card.resizedFrame(from: card.frame, edge: .e, delta: CGPoint(x: 100, y: 0))
        #expect(grown.width == 300 && grown.minX == 200)
        let shrunk = card.resizedFrame(from: card.frame, edge: .se, delta: CGPoint(x: -500, y: 0))
        #expect(shrunk.width == TerminalComputerUsePreview.minWidth)
    }

    /// With controls explicitly turned off: the top right card a click enlarges, with no drag and
    /// no expand button; a close dismisses it, and the daemon's place is not drawn.
    @Test func withTheControlsOffTheCardIsTheTopRightOne() {
        let card = TerminalComputerUsePreview()
        card.movable = false
        card.area = CGRect(x: 12, y: 12, width: 776, height: 576)
        var closed: [String] = []
        card.onClose = { closed.append($0) }
        var placed = Self.card()
        placed.place = .init(x: 0, y: 1, size: .full)
        card.show(placed)
        let size = CGSize(width: 180, height: 112)
        #expect(card.origin(for: size) == CGPoint(x: 608, y: 476), "the top-trailing corner, not the daemon's place")
        #expect(!card.full && card.expanded)
        card.toggleExpanded()
        #expect(!card.expanded)
        card.perform(NSSelectorFromString("close"))
        #expect(card.isHidden && closed == ["terminal:t1:42"])
        var hidden = Self.card()
        hidden.hidden = true
        card.show(hidden)
        #expect(card.isHidden, "no chip")
    }

    /// Parity with the agent chat's card (2026-12-03): a done card in a terminal stayed on screen for
    /// good. Now it stays its linger, goes by itself, stays gone for more done lines and comes back
    /// when the session runs again.
    @Test func aDoneCardGoesByItselfAfterItsLingerAndComesBackWhenItRunsAgain() async throws {
        #expect(TerminalComputerUsePreview.doneLinger == .seconds(3), "the agent chat's COMPUTER_USE_PREVIEW_DONE_LINGER_MS")
        let card = TerminalComputerUsePreview()
        card.lingerDuration = .milliseconds(20)
        card.show(Self.card())
        for _ in 0..<200 where card.isHidden { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!card.isHidden)
        card.show(Self.card(done: true))
        #expect(!card.isHidden, "the done card stays for its linger")
        for _ in 0..<200 where !card.isHidden { try await Task.sleep(for: .milliseconds(10)) }
        #expect(card.isHidden, "gone by itself")
        card.show(Self.card(done: true))
        #expect(card.isHidden, "another done line keeps it gone")
        card.show(Self.card())
        #expect(!card.isHidden && card.alphaValue == 1, "the session runs again: back")
        // Running again before the linger ends keeps it shown.
        card.lingerDuration = .seconds(60)
        card.show(Self.card(done: true))
        card.show(Self.card())
        #expect(!card.isHidden)
    }

    /// A drag no longer jumps about: each new frame lays the pane out, and the layout put the card
    /// back where the drag started until the release. The card's place follows the pointer during
    /// the drag, a frame with the daemon's old place keeps it, and the App hears the move once.
    @Test func aFrameDuringADragKeepsTheCardUnderThePointer() async throws {
        let host = TerminalHostView()
        host.frame = CGRect(x: 0, y: 0, width: 1000, height: 700)
        let card = TerminalComputerUsePreview()
        host.computerUsePreview = card
        var moves: [TerminalComputerUsePreview.Move] = []
        card.onMove = { _, move in moves.append(move) }
        var shown = Self.card()
        shown.place = .init()
        card.show(shown)
        for _ in 0..<200 where card.isHidden { try await Task.sleep(for: .milliseconds(10)) }
        host.layoutSubtreeIfNeeded()
        card.move(.init(x: 0.25, y: 0.5), send: false)
        let dragged = card.origin(for: card.frame.size)
        // A new frame (the daemon has not heard of the move yet) and the layout it asks for.
        card.show(shown)
        host.needsLayout = true
        host.layoutSubtreeIfNeeded()
        #expect(card.frame.origin == dragged, "the card stays under the pointer")
        #expect(moves.isEmpty, "the App hears the move on release, not on every drag event")
    }

    /// The chat card's sizes (computerUsePreview.css): small is 28% of the pane's width within
    /// 180...320 and at most 40% of its height; a tall window fits that height.
    @Test func theSmallCardFollowsThePaneAsTheChatsDoes() {
        #expect(TerminalComputerUsePreview.smallWidth(paneWidth: 500) == 180)
        #expect(TerminalComputerUsePreview.smallWidth(paneWidth: 1000) == 280)
        #expect(TerminalComputerUsePreview.smallWidth(paneWidth: 2000) == 320)
        let card = TerminalComputerUsePreview()
        card.area = CGRect(x: 12, y: 12, width: 976, height: 676)
        card.paneWidth = 1000
        card.paneHeight = 500
        card.show(Self.card())
        // A 40x25 window: the 280 pt box's height is 200 (40% of 500), so 280 wide fits it.
        #expect(card.intrinsicContentSize == NSSize(width: 280, height: 175))
        card.paneHeight = 300
        // 120 pt high at most: 192 wide.
        #expect(card.intrinsicContentSize == NSSize(width: 192, height: 120))
    }

    /// A pane narrower than the chat's COMPUTER_USE_PREVIEW_MIN_PANE shows no card; wider again, it shows.
    @Test func aNarrowPaneShowsNoCard() async throws {
        let card = TerminalComputerUsePreview()
        card.show(Self.card())
        for _ in 0..<200 where card.isHidden { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!card.isHidden)
        card.paneWidth = 599
        #expect(card.isHidden)
        card.paneWidth = 600
        #expect(!card.isHidden)
    }

    /// The cursor is drawn at the window's scale, as the chat's (cursorArtModel.ts cursorStyle).
    @Test func theCursorIsDrawnAtTheWindowsScale() {
        let card = TerminalComputerUsePreview()
        card.frame = CGRect(x: 0, y: 0, width: 400, height: 250)
        var shown = Self.card()
        shown.windowWidth = 800
        card.show(shown)
        let pointer = TerminalComputerUsePreview.cursorPointerWidth
        #expect(abs(card.cursorScale * pointer - 9.5) < 0.001, "19 pt in an 800 pt window drawn 400 wide")
        shown.windowWidth = 4000
        card.show(shown)
        #expect(abs(card.cursorScale * pointer - 8) < 0.001, "never under 8 pt")
        shown.windowWidth = nil
        card.show(shown)
        #expect(abs(card.cursorScale * pointer - 12) < 0.001, "12 pt without a window width")
    }

    /// The tip is drawn in the scaled cursor's points, so it comes back within rounding.
    static func near(_ point: CGPoint?, _ expected: CGPoint) -> Bool {
        guard let point else { return false }
        return abs(point.x - expected.x) < 0.001 && abs(point.y - expected.y) < 0.001
    }

    @Test func cursorIsTheSharedAgentCursorAndGlidesAndRipplesOnClick() {
        let card = TerminalComputerUsePreview()
        #expect(card.movable, "dragging and controls are on by default")
        card.frame = CGRect(x: 0, y: 0, width: 200, height: 100)
        card.show(Self.card())
        #expect(!card.agentCursor.root.isHidden)
        #expect(card.agentCursor.root.superlayer != nil, "the shared agent cursor draws in the card")
        #expect(Self.near(card.cursorTip, CGPoint(x: 100, y: 75)))
        var moved = Self.card()
        moved.pointer = CGPoint(x: 0.75, y: 0.5)
        moved.clicks = 3
        card.show(moved)
        #expect(Self.near(card.cursorTip, CGPoint(x: 150, y: 50)))
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            #expect(card.agentCursor.body.animation(forKey: "glide") != nil)
            #expect(card.agentCursor.root.sublayers?.contains { $0.animation(forKey: "ripple") != nil } == true)
        }
    }
}
