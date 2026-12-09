import AppKit
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Testing

/// PROBE (not shipped): what a drag that ends at its own slot animates.
@MainActor @Suite(.serialized, .closesItsWindows) struct TabDragNoOpDropProbeTests {
    @MainActor final class Harness {
        let model: TabStripModel
        let strip: TabStripView
        let window: NSWindow
        private(set) var intents: [TabStripIntent] = []

        init(tabs: Int, width: CGFloat) {
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 40), styleMask: [.borderless], backing: .buffered, defer: false)
            model = TabStripModel(tabs: (0..<tabs).map { TabItem(id: TabID("t\($0)"), title: "Tab \($0)") }, selectedID: TabID("t0"))
            strip = TabStripView(model: model)
            strip.dragsWindowFromEmptySpace = false
            strip.frame = NSRect(x: 0, y: 0, width: width, height: TabStripView.preferredHeight)
            window.contentView = strip
            window.orderFrontRegardless()
            strip.layoutSubtreeIfNeeded()
            model.intentHandler = { [unowned self] intent in
                self.intents.append(intent)
                if case .select(let id) = intent { self.model.selectedID = id }
            }
        }

        func point(_ id: String, dx: CGFloat = 12) throws -> CGPoint {
            let cell = try #require(strip.cells[TabID(id)], "no cell for \(id)")
            return strip.convert(strip.convert(CGPoint(x: cell.frame.minX + dx, y: cell.frame.midY), from: strip.tabsClip), to: nil)
        }

        func event(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                            pressure: type == .leftMouseUp ? 0 : 1))
        }

        func snapshot() -> String {
            var parts: [String] = []
            for tab in model.orderedTabs {
                guard let cell = strip.cells[tab.id] else { continue }
                let keys = (cell.layer.animationKeys() ?? []).sorted().joined(separator: ",")
                let sub = (cell.layer.sublayers ?? []).flatMap { $0.animationKeys() ?? [] }.count
                parts.append("\(tab.id.rawValue)@\(Int(cell.frame.minX))w\(Int(cell.frame.width))[\(keys)|sub\(sub)]")
            }
            let plus = (strip.newTabButton.layer?.animationKeys() ?? []).joined(separator: ",")
            parts.append("+@\(Int(strip.newTabButton.frame.minX))[\(plus)] hidden=\(strip.newTabButton.isHidden)")
            return parts.joined(separator: " ")
        }

        func path(_ points: [CGPoint]) throws -> [String] {
            var log: [String] = []
            strip.mouseDown(with: try event(.leftMouseDown, at: points[0]))
            for p in points.dropFirst() {
                strip.mouseDragged(with: try event(.leftMouseDragged, at: p))
                log.append("drag x=\(Int(p.x)) idx=\(strip.drag.map { "\($0.currentIndex)/\($0.originalIndex)" } ?? "-")")
            }
            log.append("before up: " + snapshot())
            strip.mouseUp(with: try event(.leftMouseUp, at: points.last!))
            log.append("after up:  " + snapshot())
            log.append("intents: \(intents)")
            log.append("order: \(strip.presentedTabIDs.map(\.rawValue)) override=\(String(describing: strip.orderOverride?.map(\.rawValue)))")
            return log
        }
    }

    func run(_ name: String, tabs: Int, width: CGFloat, id: String, via: [(String, CGFloat)], back: CGFloat = 0) throws {
        let h = Harness(tabs: tabs, width: width)
        defer { h.window.closeAfterTest() }
        let start = try h.point(id, dx: 30)
        var points = [start]
        for (other, dx) in via {
            let target = try h.point(other, dx: dx)
            for s in 1...6 { points.append(CGPoint(x: points.last!.x + (target.x - points.last!.x) * CGFloat(s) / 6, y: start.y)) }
        }
        let end = CGPoint(x: start.x + back, y: start.y)
        let from = points.last!
        for s in 1...8 { points.append(CGPoint(x: from.x + (end.x - from.x) * CGFloat(s) / 8, y: start.y)) }
        h.intents.removeAll()
        let log = try h.path(points)
        print("PROBE \(name)\n  " + log.joined(separator: "\n  "))
    }

    @Test func probeLastLeftAndBack() throws {
        try run("last-4tabs-wide", tabs: 4, width: 900, id: "t3", via: [("t1", 10)])
        try run("last-4tabs-narrow", tabs: 4, width: 420, id: "t3", via: [("t1", 10)])
        try run("last-6tabs-crowded", tabs: 6, width: 500, id: "t5", via: [("t3", 10)])
        try run("last-back-past-end", tabs: 4, width: 900, id: "t3", via: [("t1", 10)], back: 60)
        try run("first-right-and-back", tabs: 4, width: 900, id: "t0", via: [("t2", 60)])
        try run("middle-both-and-back", tabs: 5, width: 900, id: "t2", via: [("t0", 10), ("t4", 60)])
    }
}
