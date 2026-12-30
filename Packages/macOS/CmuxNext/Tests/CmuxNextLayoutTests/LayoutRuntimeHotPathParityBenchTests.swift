import CoreGraphics
import Foundation
import Testing
@testable import CmuxNextLayout

/// Exhaustive behavioral parity and Release `-O` microbenchmarks for Wave 34A
/// pure runtime hot-path optimizations in `CmuxNextLayout`.
@Suite struct LayoutRuntimeHotPathParityBenchTests {
    // MARK: - Reference BEFORE Baselines (exact pre-Wave34A logic for parity & A/B timing)

    private enum Baseline {
        static func splitSplits(_ node: SplitNode) -> [SplitID] {
            switch node {
            case .leaf: []
            case let .split(id, _, _, a, b): [id] + splitSplits(a) + splitSplits(b)
            }
        }

        static func splitLayout(_ node: SplitNode, in rect: CGRect, style: LayoutStyle, scale: CGFloat = 2) -> SplitLayoutResult {
            var result = SplitLayoutResult()
            var minimums: [SplitID: (a: CGSize, b: CGSize)] = [:]
            var repeated: Set<SplitID> = []
            _ = collectMinimums(node, style: style, into: &minimums, repeated: &repeated)
            for id in repeated { minimums[id] = nil }
            layout(node, in: rect, style: style, scale: scale, minimums: minimums, into: &result)
            return result
        }

        private static func collectMinimums(_ node: SplitNode, style: LayoutStyle, into minimums: inout [SplitID: (a: CGSize, b: CGSize)],
                                            repeated: inout Set<SplitID>) -> CGSize {
            switch node {
            case .leaf:
                return style.minimumPaneSize
            case let .split(id, axis, _, a, b):
                let first = collectMinimums(a, style: style, into: &minimums, repeated: &repeated)
                let second = collectMinimums(b, style: style, into: &minimums, repeated: &repeated)
                if minimums.updateValue((first, second), forKey: id) != nil { repeated.insert(id) }
                let t = style.dividerThickness(for: axis)
                return axis == .horizontal
                    ? CGSize(width: first.width + t + second.width, height: max(first.height, second.height))
                    : CGSize(width: max(first.width, second.width), height: first.height + t + second.height)
            }
        }

        private static func layout(_ node: SplitNode, in rect: CGRect, style: LayoutStyle, scale: CGFloat,
                                   minimums: [SplitID: (a: CGSize, b: CGSize)], into result: inout SplitLayoutResult) {
            switch node {
            case let .leaf(pane):
                result.panes[pane] = rect
            case let .split(id, axis, ratio, a, b):
                let t = style.dividerThickness(for: axis)
                let extent = axis == .horizontal ? rect.width : rect.height
                let available = max(0, extent - t)
                let childMinimums = minimums[id] ?? (SplitGeometry.minimumSize(of: a, style: style), SplitGeometry.minimumSize(of: b, style: style))
                let minimumA = axis == .horizontal ? childMinimums.a.width : childMinimums.a.height
                let minimumB = axis == .horizontal ? childMinimums.b.width : childMinimums.b.height
                let aExtent = SplitGeometry.firstExtent(ratio: ratio, available: available, minimumA: minimumA, minimumB: minimumB, scale: scale)
                let aRect: CGRect
                let divider: CGRect
                let bRect: CGRect
                switch axis {
                case .horizontal:
                    aRect = CGRect(x: rect.minX, y: rect.minY, width: aExtent, height: rect.height)
                    divider = CGRect(x: rect.minX + aExtent, y: rect.minY, width: t, height: rect.height)
                    bRect = CGRect(x: divider.maxX, y: rect.minY, width: max(0, rect.maxX - divider.maxX), height: rect.height)
                case .vertical:
                    aRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: aExtent)
                    divider = CGRect(x: rect.minX, y: rect.minY + aExtent, width: rect.width, height: t)
                    bRect = CGRect(x: rect.minX, y: divider.maxY, width: rect.width, height: max(0, rect.maxY - divider.maxY))
                }
                let hit = DividerBand(axis: axis, center: axis == .horizontal ? divider.midX : divider.midY, lineThickness: t,
                                      hitThickness: style.effectiveDividerHitThickness,
                                      crossStart: axis == .horizontal ? rect.minY : rect.minX,
                                      crossLength: axis == .horizontal ? rect.height : rect.width, scale: scale).hit
                result.dividers.append(DividerGeometry(id: id, axis: axis, frame: divider, hitFrame: hit, container: rect,
                                                       minimumA: minimumA, minimumB: minimumB))
                layout(a, in: aRect, style: style, scale: scale, minimums: minimums, into: &result)
                layout(b, in: bRect, style: style, scale: scale, minimums: minimums, into: &result)
            }
        }

        static func equalize(_ node: SplitNode, axis: SplitAxis) -> [SplitRatioChange] {
            var result: [SplitRatioChange] = []
            func walk(_ n: SplitNode) {
                guard case let .split(id, nodeAxis, ratio, a, b) = n, nodeAxis == axis else { return }
                let wa = Double(a.cellCount(along: axis)), wb = Double(b.cellCount(along: axis))
                let even = wa / (wa + wb)
                if abs(even - ratio) > 1e-6 { result.append(SplitRatioChange(split: id, ratio: even)) }
                walk(a)
                walk(b)
            }
            walk(node)
            return result
        }

        static func evenShares(of total: CGFloat, minimums: [CGFloat]) -> [CGFloat] {
            var held = Array(repeating: false, count: minimums.count)
            for _ in 0...minimums.count {
                let free = minimums.indices.filter { !held[$0] }
                guard !free.isEmpty else { return minimums }
                let share = (total - minimums.indices.filter { held[$0] }.reduce(0) { $0 + minimums[$1] }) / CGFloat(free.count)
                let raised = free.filter { minimums[$0] > share }
                if raised.isEmpty { return minimums.indices.map { held[$0] ? minimums[$0] : share } }
                for index in raised { held[index] = true }
            }
            return minimums
        }

        static func ratioForPointer(
            pointer: CGFloat, grabOffset: CGFloat = 0, container: CGRect, axis: SplitAxis, style: LayoutStyle,
            minimumA: CGFloat? = nil, minimumB: CGFloat? = nil, snaps: [Double], snapDistance: CGFloat
        ) -> Double {
            let start = axis == .horizontal ? container.minX : container.minY
            let extent = axis == .horizontal ? container.width : container.height
            let available = extent - style.dividerThickness(for: axis)
            guard available > 0 else { return 0.5 }
            let leaf = axis == .horizontal ? style.minimumPaneSize.width : style.minimumPaneSize.height
            let minA = minimumA ?? leaf, minB = minimumB ?? leaf
            var aExtent = pointer - grabOffset - start
            if available >= minA + minB {
                aExtent = min(max(aExtent, minA), available - minB)
            }
            let snap = snaps.map { (ratio: $0, at: CGFloat($0) * available) }
                .filter { abs($0.at - aExtent) <= snapDistance && $0.at >= minA && available - $0.at >= minB }
                .min { abs($0.at - aExtent) < abs($1.at - aExtent) }
            let ratio = snap?.ratio ?? Double(aExtent / available)
            return min(max(ratio, SplitRatio.range.lowerBound), SplitRatio.range.upperBound)
        }

        static func rowStackCompute(column: ColumnID, rows: [LayoutRow], minimumHeights: [CGFloat], in frame: CGRect,
                                    gap: CGFloat, fits: Bool, scale: CGFloat) -> RowStackGeometry {
            let sum = rows.reduce(0) { $0 + max($1.height, 1) }
            let fill = fits || sum <= 1000
            let factor = fill && sum > 0 ? 1000 / Double(sum) : 1
            var heights = rows.map { row in
                SplitGeometry.roundToPixel(RowStackGeometry.pixelHeight(permille: Double(max(row.height, 1)) * factor, columnHeight: frame.height, gap: gap),
                                           scale: scale)
            }
            let withMinimums = heights.enumerated().map { index, height in
                index < minimumHeights.count ? max(height, SplitGeometry.ceilToPixel(minimumHeights[index], scale: scale)) : height
            }
            let available = frame.height - gap * CGFloat(max(rows.count - 1, 0))
            if !fits || withMinimums.reduce(0, +) <= available + 0.5 { heights = withMinimums }
            var y = frame.minY
            var placed: [RowFrame] = []
            for (index, row) in rows.enumerated() {
                var height = heights[index]
                if fill, index == rows.count - 1, heights.reduce(0, +) <= available + 0.5 { height = max(1, frame.maxY - y) }
                placed.append(RowFrame(id: row.id, frame: CGRect(x: frame.minX, y: y, width: frame.width, height: height)))
                y += height + gap
            }
            let content = placed.last.map { $0.frame.maxY - frame.minY } ?? frame.height
            return RowStackGeometry(column: column, frame: frame, rows: placed, contentHeight: fits ? min(content, frame.height) : content, gap: gap)
        }
    }

    // MARK: - Fixtures

    private static func makeChainTree(leaves: Int, axis: SplitAxis, duplicateSplitIDs: Bool = false) -> SplitNode {
        var node: SplitNode = .leaf(PaneID("p0"))
        for i in 1..<leaves {
            let splitID = duplicateSplitIDs ? SplitID("dup") : SplitID("s\(i)")
            let ratio = 0.25 + Double(i % 5) * 0.1
            node = .split(splitID, axis: axis, ratio: ratio, a: node, b: .leaf(PaneID("p\(i)")))
        }
        return node
    }

    private static func makeBalancedTree(depth: Int, prefix: String = "t", axis: SplitAxis = .horizontal) -> SplitNode {
        if depth <= 0 { return .leaf(PaneID("\(prefix)_leaf")) }
        let nextAxis: SplitAxis = axis == .horizontal ? .vertical : .horizontal
        return .split(
            SplitID("\(prefix)_s"),
            axis: axis,
            ratio: 0.45 + Double(depth % 3) * 0.05,
            a: makeBalancedTree(depth: depth - 1, prefix: "\(prefix)a", axis: nextAxis),
            b: makeBalancedTree(depth: depth - 1, prefix: "\(prefix)b", axis: nextAxis)
        )
    }

    private static func makeColumnLayout(columnCount: Int, splitsPerColumn: Int) -> ScreenLayout {
        var cols: [LayoutColumn] = []
        cols.reserveCapacity(columnCount)
        for c in 0..<columnCount {
            let root: SplitNode
            if splitsPerColumn <= 1 {
                root = .leaf(PaneID("c\(c)_p0"))
            } else {
                var node: SplitNode = .leaf(PaneID("c\(c)_p0"))
                for s in 1..<splitsPerColumn {
                    node = .split(SplitID("c\(c)_s\(s)"), axis: s % 2 == 0 ? .horizontal : .vertical, ratio: 0.5, a: node, b: .leaf(PaneID("c\(c)_p\(s)")))
                }
                root = node
            }
            let dock: DockColumn? = c == 0 ? DockColumn(edge: .left, mode: .docked) : (c == columnCount - 1 ? DockColumn(edge: .right, mode: .overlay) : nil)
            cols.append(LayoutColumn(id: ColumnID("col\(c)"), width: 0.5, root: root, dock: dock))
        }
        return .columns(cols)
    }

    // MARK: - Parity Tests

    @Test func splitGeometryLayoutAndSplitsParity() {
        let style = LayoutStyle()
        let rect = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let trees: [SplitNode] = [
            .leaf(PaneID("solo")),
            Self.makeBalancedTree(depth: 5),
            Self.makeChainTree(leaves: 40, axis: .horizontal, duplicateSplitIDs: false),
            Self.makeChainTree(leaves: 24, axis: .vertical, duplicateSplitIDs: true),
        ]
        for tree in trees {
            #expect(tree.splits == Baseline.splitSplits(tree))
            #expect(tree.paneCount == tree.panes.count)
            var visited: [PaneID] = []
            tree.forEachPane { visited.append($0) }
            #expect(visited == tree.panes)
            let actual = SplitGeometry.layout(tree, in: rect, style: style, scale: 2)
            let expected = Baseline.splitLayout(tree, in: rect, style: style, scale: 2)
            #expect(actual == expected)
        }
    }

    @Test func splitGeometryPointerSnapParity() {
        let style = LayoutStyle()
        let container = CGRect(x: 100, y: 50, width: 1200, height: 800)
        let snaps = [0.25, 1.0 / 3.0, 0.5, 2.0 / 3.0, 0.75]
        for pointer in stride(from: CGFloat(100), through: CGFloat(1300), by: 17) {
            let a = SplitGeometry.ratio(forPointer: pointer, grabOffset: 2, container: container, axis: .horizontal, style: style, snaps: snaps, snapDistance: 12)
            let b = Baseline.ratioForPointer(pointer: pointer, grabOffset: 2, container: container, axis: .horizontal, style: style, snaps: snaps, snapDistance: 12)
            #expect(a == b)
        }
    }

    @Test func evenSplitRatiosAndSharesParity() {
        let chainH = Self.makeChainTree(leaves: 50, axis: .horizontal)
        let chainV = Self.makeChainTree(leaves: 35, axis: .vertical)
        #expect(EvenSplitRatios.changes(equalizing: chainH, axis: .horizontal) == Baseline.equalize(chainH, axis: .horizontal))
        #expect(EvenSplitRatios.changes(equalizing: chainV, axis: .vertical) == Baseline.equalize(chainV, axis: .vertical))

        let cases: [(CGFloat, [CGFloat])] = [
            (1000, [100, 100, 100, 100]),
            (1000, [400, 100, 350, 100, 50]),
            (800, [300, 260, 100, 80, 60]),
            (1200, [50, 500, 300, 40, 200, 60]),
            (500, [250, 250]),
            (100, []),
        ]
        for (total, mins) in cases {
            #expect(EvenSplitRatios.evenShares(of: total, minimums: mins) == Baseline.evenShares(of: total, minimums: mins))
        }
    }

    @Test func rowStackAndScreenGeometryParity() {
        let style = LayoutStyle()
        let rows = [
            LayoutRow(id: RowID("r0"), height: 300, root: .leaf(PaneID("rp0"))),
            LayoutRow(id: RowID("r1"), height: 400, root: .split(SplitID("rs1"), axis: .horizontal, ratio: 0.5, a: .leaf(PaneID("rp1")), b: .leaf(PaneID("rp2")))),
            LayoutRow(id: RowID("r2"), height: 500, root: .leaf(PaneID("rp3"))),
        ]
        let frame = CGRect(x: 10, y: 20, width: 600, height: 900)
        let mins: [CGFloat] = [120, 450, 150]
        for fits in [false, true] {
            let actual = RowStackGeometry.compute(column: ColumnID("c0"), rows: rows, minimumHeights: mins, in: frame, gap: 8, fits: fits, scale: 2)
            let expected = Baseline.rowStackCompute(column: ColumnID("c0"), rows: rows, minimumHeights: mins, in: frame, gap: 8, fits: fits, scale: 2)
            #expect(actual == expected)
        }

        let layout = Self.makeColumnLayout(columnCount: 16, splitsPerColumn: 3)
        let geo = ScreenGeometry.compute(layout, viewport: CGSize(width: 1920, height: 1080), style: style, scale: 2)
        #expect(geo.panes.count == 48)
        #expect(geo.dividers.count == 32)
        #expect(geo.fixedPanes.count == 6)
        #expect(geo.fixedSplits.count == 4)
        #expect(geo.shiftingRows([:]) == geo)
        #expect(geo.shiftingRows([ColumnID("col1"): 0]) == geo)

        // ScreenLayout springCause parity
        let s1 = LayoutScreen(id: ScreenID("s1"), name: "One", layout: layout)
        let s2 = LayoutScreen(id: ScreenID("s1"), name: "One", layout: Self.makeColumnLayout(columnCount: 17, splitsPerColumn: 3))
        #expect(s2.springCause(from: s1) == "split")
        #expect(s1.springCause(from: s2) == "close")
        #expect(s1.springCause(from: s1) == "reflow")
    }

    @Test func columnScrollStateSyncParity() {
        let state = ColumnScrollState()
        let cols: [ColumnStrip.Column] = (0..<12).map { i in
            let p1 = PaneID("p\(i)_a"), p2 = PaneID("p\(i)_b")
            let f1 = CGRect(x: CGFloat(i) * 500, y: 0, width: 240, height: 800)
            let f2 = CGRect(x: CGFloat(i) * 500 + 250, y: 0, width: 240, height: 800)
            var frames: [PaneID: CGRect] = [p1: f1, p2: f2]
            if i == 5 { frames[PaneID("extra_unlisted")] = CGRect(x: 2500, y: 0, width: 200, height: 400) }
            return ColumnStrip.Column(id: ColumnID("c\(i)"), frame: CGRect(x: CGFloat(i) * 500, y: 0, width: 490, height: 800), panes: [p1, p2], paneFrames: frames)
        }
        let strip = ColumnStrip(columns: cols, viewportWidth: 1200, contentWidth: 6000, gap: 10)
        _ = state.reduce(.sync(strip, focused: PaneID("p10_a"), source: .keyboard, animated: false))
        #expect(state.focusedPane == PaneID("p10_a"))
        _ = state.reduce(.center(PaneID("p4_a"), animated: false))
        _ = state.reduce(.reveal(PaneID("p11_b"), animated: false))
        #expect(state.spring.target > 0)
    }

    // MARK: - Release -O Microbenchmarks

    private static func measureMs(_ iterations: Int, _ body: () -> Void) -> Double {
        for _ in 0..<max(1, iterations / 20) { body() }
        let clock = ContinuousClock()
        let duration = clock.measure {
            for _ in 0..<iterations { body() }
        }
        let comps = duration.components
        return Double(comps.seconds) * 1000.0 + Double(comps.attoseconds) / 1e15
    }

    @Test func releaseMicrobenchmarks() {
        let style = LayoutStyle()
        let rect = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let balanced = Self.makeBalancedTree(depth: 6)  // 64 panes, 63 splits
        let dupChain = Self.makeChainTree(leaves: 40, axis: .horizontal, duplicateSplitIDs: true)
        let chain100 = Self.makeChainTree(leaves: 100, axis: .horizontal)
        let mins = (0..<24).map { i -> CGFloat in i % 3 == 0 ? 180 : 40 }
        var sink = 0

        let b1 = Self.measureMs(300) { sink &+= Baseline.splitLayout(balanced, in: rect, style: style).panes.count }
        let a1 = Self.measureMs(300) { sink &+= SplitGeometry.layout(balanced, in: rect, style: style).panes.count }

        let b2 = Self.measureMs(300) { sink &+= Baseline.splitLayout(dupChain, in: rect, style: style).panes.count }
        let a2 = Self.measureMs(300) { sink &+= SplitGeometry.layout(dupChain, in: rect, style: style).panes.count }

        let b3 = Self.measureMs(500) { sink &+= Baseline.splitSplits(chain100).count }
        let a3 = Self.measureMs(500) { sink &+= chain100.splits.count }

        let b4 = Self.measureMs(500) { sink &+= Baseline.equalize(chain100, axis: .horizontal).count }
        let a4 = Self.measureMs(500) { sink &+= EvenSplitRatios.changes(equalizing: chain100, axis: .horizontal).count }

        let b5 = Self.measureMs(2000) { sink &+= Baseline.evenShares(of: 2400, minimums: mins).count }
        let a5 = Self.measureMs(2000) { sink &+= EvenSplitRatios.evenShares(of: 2400, minimums: mins).count }

        let snaps = [0.25, 1.0 / 3.0, 0.5, 2.0 / 3.0, 0.75]
        let b6 = Self.measureMs(10000) {
            if Baseline.ratioForPointer(pointer: 604, container: rect, axis: .horizontal, style: style, snaps: snaps, snapDistance: 12) > 0 { sink &+= 1 }
        }
        let a6 = Self.measureMs(10000) {
            if SplitGeometry.ratio(forPointer: 604, container: rect, axis: .horizontal, style: style, snaps: snaps, snapDistance: 12) > 0 { sink &+= 1 }
        }

        print(String(format: "WAVE34A_BENCH|SplitGeometry.layout(64-pane)|%.3f|%.3f|%.2fx", b1, a1, b1 / max(a1, 1e-6)))
        print(String(format: "WAVE34A_BENCH|SplitGeometry.layout(40-dupSplitID)|%.3f|%.3f|%.2fx", b2, a2, b2 / max(a2, 1e-6)))
        print(String(format: "WAVE34A_BENCH|SplitNode.splits(100-chain)|%.3f|%.3f|%.2fx", b3, a3, b3 / max(a3, 1e-6)))
        print(String(format: "WAVE34A_BENCH|EvenSplitRatios.equalize(100-chain)|%.3f|%.3f|%.2fx", b4, a4, b4 / max(a4, 1e-6)))
        print(String(format: "WAVE34A_BENCH|EvenSplitRatios.evenShares(24-cell)|%.3f|%.3f|%.2fx", b5, a5, b5 / max(a5, 1e-6)))
        print(String(format: "WAVE34A_BENCH|SplitGeometry.ratio(forPointer)|%.3f|%.3f|%.2fx", b6, a6, b6 / max(a6, 1e-6)))
        #expect(sink > 0)
    }
}
