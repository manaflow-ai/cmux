import AppKit
import CmuxNextDesign
@testable import CmuxNextLayout
import CmuxNextTestSupport
import Testing

/// Shift-drag a link into a split (Lawrence 2026-12-03: "if i drag a chrome link, i want to be able to hold shift to
/// then open it as a split ... idk if this will interfere with any websites tho?"), through the layout's real AppKit
/// boundary: the hit test of the catcher over the panes (AppKit asks registered views) and the drag destination calls, with page
/// stand-ins that take URL and text drags as a Chromium page and a terminal do. The real drag sessions run in
/// `scripts/cmux-next/link-shift-drag-live.py`.
@MainActor
@Suite(.closesItsWindows, .serialized)
struct LinkShiftDragTests {
    /// A pane's content that takes link and text drops, as a page or a terminal does.
    final class Page: NSView {
        /// The drag calls it got, in order.
        var calls: [String] = []

        override init(frame: NSRect) {
            super.init(frame: frame)
            registerForDraggedTypes([.URL, .string])
        }

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { calls.append("entered"); return .copy }
        override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { calls.append("updated"); return .copy }
        override func draggingExited(_ sender: (any NSDraggingInfo)?) { calls.append("exited") }
        override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool { calls.append("prepare"); return true }
        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { calls.append("perform"); return true }
        override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) { calls.append("conclude") }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("unused") }
    }

    final class Panes: LayoutPaneContentProvider {
        var pages: [PaneID: Page] = [:]
        func makeContentView(for pane: PaneID) -> NSView {
            let page = Page(frame: .zero)
            pages[pane] = page
            return page
        }
    }

    final class Drag: NSObject, NSDraggingInfo {
        let draggingPasteboard: NSPasteboard
        var draggingLocation: NSPoint
        let draggingSequenceNumber = 1
        init(_ board: NSPasteboard, at location: NSPoint) {
            draggingPasteboard = board
            draggingLocation = location
        }
        var draggingDestinationWindow: NSWindow? { nil }
        var draggingSourceOperationMask: NSDragOperation { .every }
        var draggedImageLocation: NSPoint { draggingLocation }
        var draggedImage: NSImage? { nil }
        var draggingSource: Any? { nil }
        func slideDraggedImage(to screenPoint: NSPoint) {}
        var draggingFormation: NSDraggingFormation = .default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?,
                                    classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                    using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }
        func resetSpringLoading() {}
    }

    final class Fixture {
        let provider = Panes()
        let model = LayoutModel(screens: [LayoutScreen(id: "s", name: "s", layout: .splits(
            .split("x", axis: .horizontal, ratio: 0.5, a: .leaf("p1"), b: .leaf("p2"))))], activeScreenID: "s", focusedPane: "p1")
        let root: LayoutRootView
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
        let board = NSPasteboard(name: NSPasteboard.Name("cmux.link-shift-drag-test.\(UUID().uuidString)"))
        var buttons = 1
        var flags: NSEvent.ModifierFlags = []
        var asked: [(URL, DropTarget, Bool)] = []

        init() {
            root = LayoutRootView(model: model, contentProvider: provider)
            window.contentView = root
            window.orderFrontRegardless()
            root.layoutSubtreeIfNeeded()
            // The named pasteboard exists on the pasteboard server only once written: its change count before that is
            // not a baseline a later write moves past. Write it once before the watch reads its baseline.
            board.clearContents()
            board.setString("", forType: .string)
            root.linkWatch = LinkDragWatch(board: board, buttons: { [unowned self] in buttons }, flags: { [unowned self] in flags })
            root.linkDropHandler = { [unowned self] url, target, perform in
                asked.append((url, target, perform))
                return true
            }
        }

        func close() {
            board.releaseGlobally()
            window.closeAfterTest()
        }

        /// A new drag that carries `items` (a new drag pasteboard, as a page's drag start writes).
        func drag(_ write: (NSPasteboard) -> Void) {
            // The press that starts a drag comes before its source writes the pasteboard: the baseline is read then.
            root.linkWatch.pressed()
            let baseline = board.changeCount
            board.clearContents()
            write(board)
            // A named pasteboard's change count reaches this process after the write, not with it (2026-12-05 runs:
            // the first read after the write still saw the baseline, "no_drag": 1). A real drag's source writes long
            // before the first hit test; the stand-in waits for the count, bounded.
            let deadline = Date().addingTimeInterval(2)
            while board.changeCount == baseline, Date() < deadline {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
            }
        }

        func dragLink(_ raw: String = "https://example.com/a") {
            drag { $0.writeObjects([URL(string: raw)! as NSURL]) }
        }

        /// Window coordinates of `fraction` across pane `pane`'s frame (x from its left, y from its top).
        func point(_ pane: PaneID, x: CGFloat, y: CGFloat = 0.5) throws -> NSPoint {
            let frame = try #require(root.frame(of: pane))
            return root.convert(CGPoint(x: frame.minX + frame.width * x, y: frame.minY + frame.height * y), to: nil)
        }

        /// In the pane's right split zone, 30 pt in: the outermost points of the window answer no target until a drag
        /// has one (the drop rules' hysteresis); a real drag reaches the edge from inside.
        func rightEdge(_ pane: PaneID) throws -> NSPoint {
            let frame = try #require(root.frame(of: pane))
            return root.convert(CGPoint(x: frame.maxX - 30, y: frame.midY), to: nil)
        }

        /// The view AppKit would pick under `windowPoint` (the window's hit test).
        func hit(_ windowPoint: NSPoint) -> NSView? {
            root.hitTest(root.superview?.convert(windowPoint, from: nil) ?? windowPoint)
        }
    }

    // MARK: Without Shift: the page's drag

    /// Without Shift every point answers what it answered with no drag at all: the page and the terminal get the
    /// same drag as before, at their edges too.
    @Test func withoutShiftTheHitTestIsUnchanged() throws {
        let f = Fixture()
        defer { f.close() }
        let points = try [f.rightEdge("p2"), f.point("p2", x: 0.5), f.point("p1", x: 0.02), f.point("p1", x: 0.5)]
        f.buttons = 0
        let idle = points.map { f.hit($0) }
        f.buttons = 1
        f.dragLink()
        let dragging = points.map { f.hit($0) }
        #expect(zip(idle, dragging).allSatisfy { $0 === $1 })
        #expect(dragging.first.flatMap { $0 } === f.provider.pages["p2"])
        #expect(f.root.linkShiftCaptures == 0)
    }

    /// The hint shows on the pane under a link drag while Shift is up, in classic's words, and goes with Shift.
    @Test func aLinkDragShowsTheHoldShiftHint() throws {
        let f = Fixture()
        defer { f.close() }
        f.dragLink()
        _ = try f.hit(f.point("p2", x: 0.5))
        #expect(f.root.linkHint.isShowing, "\(f.root.linkDragReport())")
        #expect(f.root.linkHint.text == "Hold Shift to open as split")
        f.flags = .shift
        _ = try f.hit(f.point("p2", x: 0.5))
        #expect(!f.root.linkHint.isShowing)
    }

    /// The pill fits its whole text: the 2026-12-04 live run showed "Hold Shift to open as s…".
    @Test func theHintShowsItsWholeText() throws {
        let f = Fixture()
        defer { f.close() }
        f.dragLink()
        _ = try f.hit(f.point("p2", x: 0.5))
        let label = try #require(f.root.linkHint.subviews.compactMap { $0 as? NSTextField }.first
            ?? f.root.linkHint.subviews.flatMap(\.subviews).compactMap { $0 as? NSTextField }.first)
        let needed = ("Hold Shift to open as split" as NSString).size(withAttributes: [.font: try #require(label.font)]).width
        #expect(label.frame.width >= ceil(needed))
    }

    /// Over a column gap or the window's edge (no pane under the pointer) the hint stays up: the 2026-12-04 live run
    /// hid it there ("hint_hides": {"hit": 1}), the very place a Shift drop opens a new column.
    @Test func theHintStaysOverTheWindowsEdge() throws {
        let f = Fixture()
        defer { f.close() }
        f.dragLink()
        _ = try f.hit(f.point("p2", x: 0.5))
        #expect(f.root.linkHint.isShowing)
        let edge = f.root.convert(CGPoint(x: f.root.bounds.maxX - 1, y: f.root.bounds.midY), to: nil)
        _ = f.hit(edge)
        #expect(f.root.linkHint.isShowing)
    }

    // MARK: With Shift: the layout's targets at the edges, the page keeps its middle

    @Test func shiftTakesPaneEdgesAndLeavesThePageItsMiddle() throws {
        let f = Fixture()
        defer { f.close() }
        f.dragLink()
        f.flags = .shift
        #expect(try f.hit(f.rightEdge("p2")) === f.root.linkShift.catcher, "\(f.root.linkDragReport())")
        #expect(try f.hit(f.point("p1", x: 0.04)) === f.root.linkShift.catcher)
        #expect(try f.hit(f.point("p2", x: 0.5)) === f.provider.pages["p2"])
        #expect(f.root.linkShiftCaptures == 2)
    }

    /// The drop at a Shift-taken edge opens the link there: a split of that pane on that side.
    @Test func aShiftDropAtAnEdgeOpensTheLinkInASplit() throws {
        let f = Fixture()
        defer { f.close() }
        f.dragLink("https://example.com/pr/1")
        f.flags = .shift
        let p2 = try #require(f.root.frame(of: "p2"))
        let at = f.root.convert(CGPoint(x: p2.maxX - 40, y: p2.midY), to: nil)
        #expect(f.hit(at) === f.root.linkShift.catcher)
        let drag = Drag(f.board, at: at)
        let answer1 = f.root.draggingEntered(drag)
        #expect(answer1 == .copy)
        #expect(f.root.dropHighlightShowing)
        let answer2 = f.root.performDragOperation(drag)
        #expect(answer2)
        let opened = try #require(f.asked.last)
        #expect(opened.0.absoluteString == "https://example.com/pr/1")
        #expect(opened.1 == .pane("p2", .right))
        #expect(opened.2)
    }

    /// Shift pressed after the drag entered the layout (over its tab bar, say) still opens the targets.
    @Test func shiftPressedAfterTheDragEnteredOpensTheTargets() throws {
        let f = Fixture()
        defer { f.close() }
        f.drag { $0.setString("https://example.com/later", forType: .string) }
        let at = try f.rightEdge("p2")
        let drag = Drag(f.board, at: at)
        let answer3 = f.root.draggingEntered(drag)
        #expect(answer3 == [])
        f.flags = .shift
        let answer4 = f.root.draggingUpdated(drag)
        #expect(answer4 == .copy)
        let answer5 = f.root.performDragOperation(drag)
        #expect(answer5)
        #expect(f.asked.last?.0.absoluteString == "https://example.com/later")
    }

    /// AppKit asks only the views registered for a drag's types for their hit test (a terminal that takes links is
    /// one): the catcher is registered and sits over every screen, its frame the layout's.
    @Test func theCatcherIsRegisteredAndOverTheScreens() throws {
        let f = Fixture()
        defer { f.close() }
        let catcher = f.root.linkShift.catcher
        #expect(Set(catcher.registeredDraggedTypes).isSuperset(of: [.URL, .string]))
        #expect(catcher.frame == f.root.bounds)
        let index = try #require(f.root.subviews.firstIndex { $0 === catcher })
        #expect(f.root.subviews.indices.filter { f.root.subviews[$0] is ScreenContentView }.allSatisfy { $0 < index })
    }

    /// The hint is drawn at its own size: its glass never spreads over the layout.
    @Test func theHintsGlassIsThePillsSize() throws {
        let f = Fixture()
        defer { f.close() }
        f.dragLink()
        _ = try f.hit(f.point("p2", x: 0.5))
        #expect(f.root.linkHint.isShowing)
        #expect(f.root.linkHint.frame.width < 400)
        #expect(f.root.linkHint.subviews.allSatisfy { $0.frame.width <= f.root.linkHint.bounds.width && $0.frame.height <= f.root.linkHint.bounds.height })
    }

    /// Shift released over the page's edge gives the drag back: no target, no drop.
    @Test func shiftReleasedMidDragGivesTheDragBack() throws {
        let f = Fixture()
        defer { f.close() }
        f.dragLink()
        f.flags = .shift
        let at = try f.rightEdge("p2")
        let drag = Drag(f.board, at: at)
        let answer6 = f.root.draggingEntered(drag)
        #expect(answer6 == .copy)
        f.flags = []
        let answer7 = f.root.draggingUpdated(drag)
        #expect(answer7 == [])
        #expect(!f.root.dropHighlightShowing)
        #expect(f.hit(at) === f.provider.pages["p2"])
        #expect(!f.asked.contains { $0.2 })
        // Pressed again: the targets come back.
        f.flags = .shift
        #expect(f.hit(at) === f.root.linkShift.catcher)
        let answer8 = f.root.draggingUpdated(drag)
        #expect(answer8 == .copy)
    }

    /// AppKit gives the drag to the catcher wherever it lies (it routes by registration, not by hit test: the
    /// 2026-12-04 live run's page got no `dragover`). Without Shift the catcher hands every call to the page below.
    @Test func withoutShiftThePageGetsEveryDragCall() throws {
        let f = Fixture()
        defer { f.close() }
        f.dragLink()
        let catcher = f.root.linkShift.catcher
        let page = try #require(f.provider.pages["p2"])
        let drag = Drag(f.board, at: try f.rightEdge("p2"))
        let answer9 = catcher.draggingEntered(drag)
        #expect(answer9 == .copy)
        let answer10 = catcher.draggingUpdated(drag)
        #expect(answer10 == .copy)
        let answer11 = catcher.prepareForDragOperation(drag)
        #expect(answer11)
        let answer12 = catcher.performDragOperation(drag)
        #expect(answer12)
        catcher.concludeDragOperation(drag)
        #expect(page.calls == ["entered", "updated", "prepare", "perform", "conclude"])
        #expect(!f.asked.contains { $0.2 })
        #expect(!f.root.dropHighlightShowing)
    }

    /// Shift at the page's edge takes the drag from the page (it gets `draggingExited`); Shift up gives it back.
    @Test func shiftTakesTheDragFromThePageAndGivesItBack() throws {
        let f = Fixture()
        defer { f.close() }
        f.dragLink()
        let catcher = f.root.linkShift.catcher
        let page = try #require(f.provider.pages["p2"])
        let drag = Drag(f.board, at: try f.rightEdge("p2"))
        _ = catcher.draggingEntered(drag)
        f.flags = .shift
        let answer13 = catcher.draggingUpdated(drag)
        #expect(answer13 == .copy)
        #expect(page.calls == ["entered", "exited"])
        #expect(f.root.dropHighlightShowing)
        f.flags = []
        _ = catcher.draggingUpdated(drag)
        #expect(page.calls == ["entered", "exited", "entered"])
        #expect(!f.root.dropHighlightShowing)
        // The middle of the page stays the page's with Shift.
        f.flags = .shift
        drag.draggingLocation = try f.point("p2", x: 0.5)
        _ = catcher.draggingUpdated(drag)
        #expect(page.calls.last == "updated")
        let answer14 = catcher.performDragOperation(drag)
        #expect(answer14)
        #expect(page.calls.last == "perform")
    }

    // MARK: What is not a link drag

    /// A page's own drag data, an image, files and plain text never get the targets; a selection that is exactly one
    /// web address does.
    @Test func pageOwnedImageAndTextDragsNeverGetTheTargets() throws {
        let f = Fixture()
        defer { f.close() }
        f.flags = .shift
        let edge = try f.rightEdge("p2")
        let page = f.provider.pages["p2"]
        f.drag {
            $0.declareTypes([.URL, NSPasteboard.PasteboardType("org.chromium.web-custom-data")], owner: nil)
            $0.setString("https://linear.app/issue/1", forType: .URL)
        }
        #expect(f.hit(edge) === page)
        f.drag {
            $0.declareTypes([.URL, .tiff], owner: nil)
            $0.setString("https://example.com/pic.png", forType: .URL)
            $0.setData(Data([0]), forType: .tiff)
        }
        #expect(f.hit(edge) === page)
        f.drag { $0.writeObjects([URL(fileURLWithPath: "/tmp/a.txt") as NSURL]) }
        #expect(f.hit(edge) === page)
        f.drag { $0.setString("some plain words", forType: .string) }
        #expect(f.hit(edge) === page)
        f.drag { $0.setString("mailto:me@example.com", forType: .string) }
        #expect(f.hit(edge) === page)
        f.drag { $0.setString("  https://example.com/selected-url \n", forType: .string) }
        #expect(f.hit(edge) === f.root.linkShift.catcher)
        #expect(f.root.linkShiftCaptures == 1)
        // The layout takes the selection's drop (it registers plain text) and opens the address at that edge.
        #expect(f.root.linkShift.catcher.registeredDraggedTypes.contains(.string))
        let drag = Drag(f.board, at: edge)
        let answer15 = f.root.draggingEntered(drag)
        #expect(answer15 == .copy)
        let answer16 = f.root.performDragOperation(drag)
        #expect(answer16)
        #expect(f.asked.last?.0.absoluteString == "https://example.com/selected-url")
        #expect(f.asked.last?.1 == .pane("p2", .right))
    }

    /// A press in the App after the drag pasteboard was written (a click, a text selection, a tab drag that tracks the
    /// mouse itself) is no link drag, and neither is a pointer with no button down.
    @Test func noDragAfterAPressHereOrWithNoButtonDown() throws {
        let f = Fixture()
        defer { f.close() }
        f.flags = .shift
        f.dragLink()
        let edge = try f.rightEdge("p2")
        f.root.linkWatch.pressed()
        #expect(f.hit(edge) === f.provider.pages["p2"])
        f.dragLink()
        f.buttons = 0
        #expect(f.hit(edge) === f.provider.pages["p2"])
        f.buttons = 1
        #expect(f.hit(edge) === f.root.linkShift.catcher)
        // The pasteboard is read once per drag, not per move.
        let reads = f.root.linkWatch.reads
        for _ in 0..<50 { _ = f.hit(edge) }
        #expect(f.root.linkWatch.reads == reads)
    }
}
