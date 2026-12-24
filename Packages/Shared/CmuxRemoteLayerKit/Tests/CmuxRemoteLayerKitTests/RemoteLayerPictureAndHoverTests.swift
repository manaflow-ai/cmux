import AppKit
import Testing
@testable import CmuxRemoteLayerKit
import CmuxRemoteLayerWire

// These make a borderless window that is never shown (no NSApplication, no CAContext).

@Suite("Pictures for cmux's screenshots")
@MainActor
struct RemoteLayerPictureTests {
    static func fill(_ rep: NSBitmapImageRep) {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        // Noise, so PNG cannot squeeze it: the size limit decides the scale.
        var generator = SystemRandomNumberGenerator()
        for x in stride(from: 0, to: rep.size.width, by: 1) {
            for y in stride(from: 0, to: rep.size.height, by: 1) {
                NSColor(red: .random(in: 0...1, using: &generator), green: .random(in: 0...1, using: &generator),
                        blue: .random(in: 0...1, using: &generator), alpha: 1).setFill()
                NSRect(x: x, y: y, width: 1, height: 1).fill()
            }
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    @Test("a picture that fits goes at the window's scale")
    func fitsAtScale() throws {
        let encoded = try #require(RemoteLayerHelper.encodePicture(size: NSSize(width: 40, height: 30), scale: 2, maxBytes: 1 << 20, draw: Self.fill))
        #expect(encoded.scale == 2)
        let rep = try #require(NSBitmapImageRep(data: encoded.png))
        #expect(rep.pixelsWide == 80)
        #expect(rep.pixelsHigh == 60)
    }

    @Test("a picture too big for the wire goes smaller, and none when nothing fits")
    func fallsBack() throws {
        let size = NSSize(width: 60, height: 60)
        let full = try #require(RemoteLayerHelper.encodePicture(size: size, scale: 2, maxBytes: 1 << 20, draw: Self.fill))
        // Too small for 2x, room for 1x (a quarter of the pixels).
        let limit = (full.png.count + 2) / 3 * 4 / 2
        let smaller = try #require(RemoteLayerHelper.encodePicture(size: size, scale: 2, maxBytes: limit, draw: Self.fill))
        #expect(smaller.scale < 2)
        #expect(RemoteLayerHelper.encodePicture(size: size, scale: 2, maxBytes: 16, draw: Self.fill) == nil)
    }

    @Test("an empty size gives no picture")
    func emptySize() {
        #expect(RemoteLayerHelper.encodePicture(size: .zero, scale: 2, maxBytes: 1 << 20) { _ in } == nil)
    }
}

/// Counts AppKit's requests for tracking areas.
@MainActor
final class CountingView: NSView {
    var updates = 0
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        updates += 1
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    var entered = 0
    override func mouseEntered(with event: NSEvent) { entered += 1 }

    var exited = 0
    override func mouseExited(with event: NSEvent) { exited += 1 }
}

@Suite("Hover in a window the pointer never enters")
@MainActor
struct RemoteLayerHoverTests {
    static func window(with view: NSView) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        view.frame = NSRect(x: 0, y: 0, width: 100, height: 100)
        content.addSubview(view)
        window.contentView = content
        return window
    }

    @Test("views get their tracking areas once, the pointer enters them, and a new view gets its own")
    func asksEachViewOnce() {
        let first = CountingView()
        let window = Self.window(with: first)
        let hover = RemoteLayerHover(window: window)
        let before = first.updates
        hover.moved(to: NSPoint(x: 50, y: 50), flags: [], timestamp: 0)
        #expect(first.updates == before + 1)
        #expect(first.entered == 1)
        hover.moved(to: NSPoint(x: 60, y: 50), flags: [], timestamp: 0)
        #expect(first.updates == before + 1)  // not asked again, so the area keeps its identity and no second enter
        #expect(first.entered == 1)

        let second = CountingView(frame: NSRect(x: 100, y: 0, width: 100, height: 100))
        window.contentView?.addSubview(second)
        let secondBefore = second.updates
        hover.moved(to: NSPoint(x: 150, y: 50), flags: [], timestamp: 0)
        #expect(second.updates == secondBefore + 1)
        #expect(second.entered == 1)

        hover.refreshTrackingAreas(all: true)  // the window's size changed: every view again
        #expect(first.updates == before + 2)
    }

    @Test("a visible-rect area covers its view only, not what its ancestors show beyond it")
    func visibleRectAreaStaysInItsView() {
        // The sample's layout: a zone in the right column of a content view that does not clip (macOS 14 and later
        // views do not clip to their bounds, so the zone's visibleRect reaches over the whole window).
        let zone = CountingView()
        let window = Self.window(with: zone)
        zone.frame = NSRect(x: 120, y: 10, width: 60, height: 30)
        let hover = RemoteLayerHover(window: window)
        #expect(RemoteLayerHover.visibleArea(of: zone) == zone.bounds)

        hover.moved(to: NSPoint(x: 40, y: 60), flags: [], timestamp: 0)  // left column: outside the zone
        #expect(zone.entered == 0)
        hover.moved(to: NSPoint(x: 150, y: 25), flags: [], timestamp: 0)  // inside it
        #expect(zone.entered == 1)
        hover.moved(to: NSPoint(x: 150, y: 80), flags: [], timestamp: 0)  // above it, same column
        #expect(zone.exited == 1)
    }

    @Test("while a menu is open hover waits, then catches up to where the pointer went")
    func waitsForATrackingLoop() {
        let zone = CountingView()
        let window = Self.window(with: zone)
        zone.frame = NSRect(x: 120, y: 10, width: 60, height: 30)
        let hover = RemoteLayerHover(window: window)
        var cursors: [String] = []
        hover.onCursor = { cursors.append($0.name) }

        hover.frozen = true  // the helper opened a menu
        hover.moved(to: NSPoint(x: 150, y: 25), flags: [], timestamp: 0)
        #expect(zone.entered == 0)
        #expect(cursors.isEmpty)
        hover.frozen = false  // it closed with the pointer over the zone
        #expect(zone.entered == 1)
        #expect(cursors == [RemoteLayerCursorName.arrow.rawValue])

        hover.frozen = true
        hover.moved(to: NSPoint(x: 40, y: 60), flags: [], timestamp: 0)
        hover.exited(flags: [], timestamp: 0)  // and the pointer left the pane before it closed
        #expect(zone.exited == 0)
        hover.frozen = false
        #expect(zone.exited == 1)
        #expect(zone.entered == 1)
    }

    @Test("a view in a scroll view's clip covers only the part the clip shows")
    func visibleRectAreaClipsToScrollView() {
        let document = CountingView(frame: NSRect(x: 0, y: 0, width: 100, height: 400))
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        scroll.documentView = document
        let window = Self.window(with: NSView())
        window.contentView?.addSubview(scroll)
        let area = RemoteLayerHover.visibleArea(of: document)
        #expect(area.height <= 100)
        #expect(area.width <= 100)
    }
}

@Suite("Tracking loops")
@MainActor
struct RemoteLayerTrackingLoopTests {
    /// One pass of the main run loop in `mode`, held open by a timer so it does not return at once.
    static func pass(_ mode: RunLoop.Mode) {
        let timer = Timer(timeInterval: 0.001, repeats: false) { _ in }
        RunLoop.main.add(timer, forMode: mode)
        _ = RunLoop.main.run(mode: mode, before: Date(timeIntervalSinceNow: 0.05))
        timer.invalidate()
    }

    @Test("a menu's many passes are one start and one end")
    func oneStartOneEnd() {
        var changes: [Bool] = []
        let loops = RemoteLayerTrackingLoops { changes.append($0) }
        for _ in 0..<5 { Self.pass(.eventTracking) }  // one pass per event while the menu is open
        #expect(changes == [true])
        Self.pass(.default)  // the menu closed: the run loop is back in its default mode
        #expect(changes == [true, false])
        Self.pass(.default)
        #expect(changes == [true, false])
        withExtendedLifetime(loops) {}
    }

    @Test("a loop that ends into a modal panel (a button that runs an alert) ends there")
    func endsIntoAModal() {
        var changes: [Bool] = []
        let loops = RemoteLayerTrackingLoops { changes.append($0) }
        Self.pass(.eventTracking)
        Self.pass(.modalPanel)
        #expect(changes == [true, false])
        withExtendedLifetime(loops) {}
    }
}
