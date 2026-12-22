import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import ImageIO
import Metal
import Testing
import UniformTypeIdentifiers

/// The Metal list draws what the row views draw (`SidebarMetalList`): each state shown on two real lists of the same
/// size and appearance, one drawing with its row views, one with Metal, rendered and compared pixel by pixel. The
/// list drawn with views is its layer tree (`CALayer.render`); the Metal list is its offscreen frame under the list's
/// own layer tree (the card, the rename field and the gap still draw there), as on screen.
///
/// Each state writes `before` (views), `after` (Metal) and a diff image, and prints `METALPARITY {json}` with the
/// largest and mean channel difference (0-255) and the share of pixels off by more than 8. The images go to
/// `CMUX_METAL_PARITY_OUT` (default: the package's `.build/metal-sidebar-parity`, which a fleet step returns).
@MainActor @Suite(.serialized, .closesItsWindows, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "the Metal list needs a GPU"))
struct SidebarMetalRenderParityTests {
    typealias Run = SidebarMetalDragParityTests.Run

    init() { Motion.reduceMotionOverride = true }

    nonisolated struct State: CustomTestStringConvertible, Sendable {
        var name: String
        var dark: Bool
        var testDescription: String { "\(name)-\(dark ? "dark" : "light")" }
    }

    nonisolated static let names = ["groups", "selection", "hover", "badges", "middrag", "rename", "empty", "n5000", "emoji", "foldsel", "foldnow"]
    nonisolated static let states: [State] = names.flatMap { [State(name: $0, dark: false), State(name: $0, dark: true)] }

    static func nodes(_ name: String) -> [SidebarNode] {
        switch name {
        case "empty": []
        case "n5000": Run.fixture(loose: 5_000)
        case "badges": Run.fixture { id, ws in
            switch id {
            case "w1": ws.unread = .count(3)
            case "w2": ws.unread = .dot
            case "w3": ws.activity = .working(progress: nil)
            case "m1": ws.activity = .success
            case "m2": ws.activity = .error
            default: break
            }
        }
        // A title with a color glyph: the row views show the ink's silhouette (`SidebarMetalColorGlyphTests`).
        case "emoji": Run.fixture { id, ws in if id == "w2" { ws.title = "nightly rename \u{2705}" } }
        default: Run.fixture()
        }
    }

    /// Puts `run` in `name`'s state.
    static func setUp(_ name: String, _ run: Run) throws {
        let list = run.list
        switch name {
        case "selection":
            list.model.click(WorkspaceID("w2"))
            list.reload(animated: false)
        case "hover":
            list.setHovered(.workspace(WorkspaceID("w3")))
            // The hovered row's own view draws it, shown in the turn the Metal list draws the row (`drawAhead`).
            list.layoutSubtreeIfNeeded()
            list.metal?.flush()
            _ = list.metal?.view.surface.renderImage()
        case "middrag":
            let w2 = try run.row(.workspace(WorkspaceID("w2")))
            try run.drag(.workspace(WorkspaceID("w1"))) { card in w2.y + w2.height / 2 + 1 - card.maxY }
        case "rename":
            list.inlineRename.begin(.workspace(WorkspaceID("w2")))
        case "foldsel":
            // The selection inside a folded group: its header stands for it (the bench stills' collapsed dark pose,
            // whose header band showed a second coat of the group's color on the Metal list).
            list.model.selectedItem = .workspace(WorkspaceID("c1"))
            list.model.selection = [WorkspaceID("c1")]
            list.reload(animated: false)
        case "foldnow":
            // The bench pose itself: the selected row's open group folds once the list has shown it, as a person's
            // fold does (`SidebarListBenchSubject.poseCollapsed`).
            list.model.selectedItem = .workspace(WorkspaceID("m1"))
            list.model.selection = [WorkspaceID("m1")]
            list.reload(animated: false)
            list.layoutSubtreeIfNeeded()
            list.metal?.flush()
            _ = list.model.setGroupCollapsed(GroupID("g"), true)
        case "n5000":
            if let row = list.displayed.row(for: .workspace(WorkspaceID("w2500"))) { run.scroll(toY: row.y) }
        default:
            break
        }
        list.layoutSubtreeIfNeeded()
        list.metal?.flush()
    }

    @Test(arguments: states) func theMetalListDrawsWhatTheRowViewsDraw(_ state: State) throws {
        let appearance: NSAppearance.Name = state.dark ? .darkAqua : .aqua
        let old = Run(metal: false, height: 520, nodes: Self.nodes(state.name), appearance: appearance)
        defer { old.close() }
        let metal = Run(metal: true, height: 520, nodes: Self.nodes(state.name), appearance: appearance)
        defer { metal.close() }
        try Self.setUp(state.name, old)
        try Self.setUp(state.name, metal)
        let before = try #require(SidebarMetalParityImages.views(old), "the views drew nothing")
        let after = try #require(SidebarMetalParityImages.metal(metal), "the Metal list drew nothing")
        let diff = try #require(SidebarMetalParityImages.compare(before, after))
        let name = "\(state.name)-\(state.dark ? "dark" : "light")"
        SidebarMetalParityImages.write(before, "mac-before-\(name)")
        SidebarMetalParityImages.write(after, "mac-metal-\(name)")
        SidebarMetalParityImages.write(diff.image, "compare-mac-\(name)")
        let line = "{\"state\":\"\(name)\",\"max\":\(diff.max),\"mean\":\(String(format: "%.3f", diff.mean)),\"over8\":\(String(format: "%.5f", diff.over8)),\"flipped\":\(diff.flipped),\"width\":\(before.width),\"height\":\(before.height)}"
        print("METALPARITY \(line)")
        if let metalList = metal.list.metal {
            print("METALCOUNTERS {\"state\":\"\(name)\",\"rows\":\(metalList.counters.rowsDrawn),\"rects\":\(metalList.counters.rects),\"texts\":\(metalList.counters.texts),\"pictures\":\(metalList.counters.pictures),\"spinners\":\(metalList.counters.spinners),\"dropped\":\(metalList.counters.dropped)}")
        }
        if state.name == "groups", !state.dark { Self.dumpTrees(old: old, metal: metal) }
        if state.name.hasPrefix("fold") { Self.dumpTop(old, "old", name); Self.dumpTop(metal, "metal", name) }
        // On a screen (a display step) the two lists must match: at most 0.3% of pixels off by more than 8. A headless
        // host renders both without their appearance (light and dark come out the same, 17 to 27% over 8 on suite35), so
        // there the numbers are printed and not judged; the cmux23 stills are the screen's evidence.
        if SidebarMetalFoldCurveTests.displayRequired {
            #expect(diff.over8 <= 0.003, "\(name): \(String(format: "%.2f", diff.over8 * 100))% of pixels differ by more than 8")
        }
    }

    /// One workspace row's layer tree on each list (`METALTREE` lines): what each render had to draw.
    static func dumpTrees(old: Run, metal: Run) {
        let key = SidebarRowKey.workspace(WorkspaceID("w2"))
        print("METALTREE old rowViews=\(old.list.rowViews.count) subviews=\(old.list.subviews.count) listLayer=\(old.list.layer != nil) windowVisible=\(old.window.isVisible) occlusion=\(old.window.occlusionState.rawValue)")
        if let view = old.list.rowViews[key] { dump(view.layer, "old", 0) } else { print("METALTREE old: no view for w2") }
        guard let list = metal.list.metal, let row = metal.list.displayed.row(for: key) else { return }
        let template = list.template(for: key, in: metal.list)
        metal.list.configure(template, row: row, animated: false)
        SidebarMetalList.settle(template)
        print("METALTREE metal template=\(type(of: template)) frame=\(template.frame) superview=\(String(describing: template.superview.map { type(of: $0) })) window=\(template.window != nil)")
        dump(template.layer, "metal", 0)
    }

    /// What draws over the top rows on each list (`METALTOP` lines): the Metal frame's rows there, ghosts included, and
    /// every shown layer of the list's own over them.
    static func dumpTop(_ run: Run, _ side: String, _ name: String) {
        let band = CGRect(x: 0, y: 0, width: run.list.bounds.width, height: 80)
        if let frame = run.list.metal?.view.engine.lastFrame {
            for row in frame.rows where row.origin.y < band.maxY {
                print("METALTOP \(name) \(side) frame id=\(row.id) index=\(row.index.map(String.init) ?? "ghost") y=\(row.origin.y) op=\(row.opacity) items=\(row.display.items.count) under=\(row.under.count)")
            }
        }
        func walk(_ layer: CALayer, _ depth: Int) {
            guard !layer.isHidden, layer.opacity > 0, depth < 4 else { return }
            let frame = run.list.layer.map { layer.convert(layer.bounds, to: $0) } ?? layer.frame
            guard frame.intersects(band) else { return }
            let view = layer.delegate as? NSView
            if layer.backgroundColor != nil || layer.contents != nil || view is SidebarRowView {
                print("METALTOP \(name) \(side) layer \(String(repeating: " ", count: depth))\(type(of: layer)) view=\(view.map { "\(type(of: $0))" } ?? "-") frame=\(frame) op=\(layer.opacity) bg=\(layer.backgroundColor.map { "\($0.components ?? [])" } ?? "-")")
            }
            for child in layer.sublayers ?? [] { walk(child, depth + 1) }
        }
        if let layer = run.list.layer { walk(layer, 0) }
        print("METALTOP \(name) \(side) keys rowViews=\(run.list.rowViews.keys.map { "\($0)" }.sorted()) selected=\(String(describing: run.list.selectedRowKey)) stuck=\(String(describing: run.list.stuckHeader?.key))")
    }

    static func dump(_ layer: CALayer?, _ side: String, _ depth: Int) {
        guard let layer, depth < 7 else { return }
        let view = layer.delegate as? NSView
        let label = (view as? NSTextField)?.stringValue ?? (layer as? CATextLayer).map { "\($0.string ?? "")" } ?? ""
        print("METALTREE \(side) \(String(repeating: "  ", count: depth))\(type(of: layer)) view=\(view.map { "\(type(of: $0))" } ?? "-") hidden=\(layer.isHidden)/\(view?.isHidden ?? false) op=\(layer.opacity) frame=\(layer.frame) contents=\(layer.contents != nil) mask=\(layer.mask != nil) bg=\(layer.backgroundColor != nil) subs=\(layer.sublayers?.count ?? 0) '\(label.prefix(20))'")
        for child in layer.sublayers ?? [] { dump(child, side, depth + 1) }
    }
}

/// Rendering and comparing the two lists' pixels (`SidebarMetalRenderParityTests`).
@MainActor enum SidebarMetalParityImages {
    static func context(_ width: Int, _ height: Int) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    /// The scroll view's visible list as its layers draw it, top row first.
    static func layers(_ run: SidebarMetalDragParityTests.Run, into ctx: CGContext, scale: CGFloat) {
        let clip = run.scroll.contentView
        guard let layer = run.list.layer else { return }
        ctx.saveGState()
        ctx.scaleBy(x: scale, y: scale)
        // The list is flipped: its y runs down, the context's up.
        ctx.translateBy(x: 0, y: clip.bounds.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.translateBy(x: 0, y: -clip.bounds.minY)
        layer.render(in: ctx)
        ctx.restoreGState()
    }

    static func size(_ run: SidebarMetalDragParityTests.Run) -> (width: Int, height: Int, scale: CGFloat) {
        let scale = run.window.backingScaleFactor
        let clip = run.scroll.contentView.bounds.size
        return (Int(clip.width * scale), Int(clip.height * scale), scale)
    }

    static func views(_ run: SidebarMetalDragParityTests.Run) -> CGImage? {
        let (width, height, scale) = size(run)
        guard let ctx = context(width, height) else { return nil }
        layers(run, into: ctx, scale: scale)
        return ctx.makeImage()
    }

    /// The Metal frame, with the list's own layers (rows hidden; the card, the field, the gap) over it.
    static func metal(_ run: SidebarMetalDragParityTests.Run) -> CGImage? {
        guard let metal = run.list.metal, let frame = metal.view.surface.renderImage() else { return nil }
        let (width, height, scale) = size(run)
        guard let ctx = context(width, height) else { return nil }
        ctx.draw(frame, in: CGRect(x: 0, y: 0, width: width, height: height))
        layers(run, into: ctx, scale: scale)
        return ctx.makeImage()
    }

    static func pixels(_ image: CGImage, _ width: Int, _ height: Int) -> [UInt8] {
        guard let ctx = context(width, height) else { return [] }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = ctx.data else { return [] }
        return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: width * height * 4))
    }

    struct Diff {
        var image: CGImage
        var max: Int
        var mean: Double
        var over8: Double
        var flipped: Bool
    }

    /// The per-pixel difference of `a` and `b` (the larger channel difference of each pixel), as an image: the pixels
    /// that differ in red, four times as bright, over `a` in grey. Also tried with `b` upside down, the better one kept.
    static func compare(_ a: CGImage, _ b: CGImage) -> Diff? {
        let width = a.width, height = a.height
        let pa = pixels(a, width, height)
        let pb = pixels(b, width, height)
        guard pa.count == width * height * 4, pb.count == pa.count else { return nil }
        func measure(flip: Bool) -> (max: Int, sum: Double, over8: Int, deltas: [UInt8]) {
            var deltas = [UInt8](repeating: 0, count: width * height)
            var most = 0, sum = 0.0, over = 0
            for y in 0..<height {
                let by = flip ? height - 1 - y : y
                for x in 0..<width {
                    let i = (y * width + x) * 4, j = (by * width + x) * 4
                    var d = 0
                    for c in 0..<4 { d = Swift.max(d, abs(Int(pa[i + c]) - Int(pb[j + c]))) }
                    deltas[y * width + x] = UInt8(d)
                    most = Swift.max(most, d)
                    sum += Double(d)
                    if d > 8 { over += 1 }
                }
            }
            return (most, sum, over, deltas)
        }
        let straight = measure(flip: false), turned = measure(flip: true)
        let best = turned.sum < straight.sum ? turned : straight
        guard let ctx = context(width, height), let out = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        for p in 0..<(width * height) {
            let grey = UInt8((Int(pa[p * 4]) + Int(pa[p * 4 + 1]) + Int(pa[p * 4 + 2])) / 6)
            let d = Int(best.deltas[p])
            out[p * 4] = UInt8(Swift.min(255, Int(grey) + d * 4))
            out[p * 4 + 1] = d > 0 ? grey / 2 : grey
            out[p * 4 + 2] = d > 0 ? grey / 2 : grey
            out[p * 4 + 3] = 255
        }
        guard let image = ctx.makeImage() else { return nil }
        let count = Double(width * height)
        return Diff(image: image, max: best.max, mean: best.sum / count, over8: Double(best.over8) / count,
                    flipped: turned.sum < straight.sum)
    }

    static var folder: URL {
        let path = ProcessInfo.processInfo.environment["CMUX_METAL_PARITY_OUT"]
            ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent(".build/metal-sidebar-parity").path
        let url = URL(fileURLWithPath: path, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func write(_ image: CGImage, _ name: String) {
        let url = folder.appendingPathComponent(name + ".png")
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
    }
}
