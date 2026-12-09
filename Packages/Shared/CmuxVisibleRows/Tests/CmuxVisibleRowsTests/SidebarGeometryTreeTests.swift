import CmuxVisibleRows
import CoreGraphics
import Testing

@Suite struct SidebarGeometryTreeTests {
    private static let compact = SidebarGeometryMetrics(
        oneLineHeight: 26, twoLineHeight: 40, threeLineHeight: 54,
        sectionHeaderHeight: 22, emptyRowHeight: 24, statusLineHeight: 14,
        statusBlockHeight: 18, progressBarHeight: 4, rowSpacing: 1,
        sectionSpacing: 8, topPadding: 4, bottomPadding: 8
    )

    private static let spacious = SidebarGeometryMetrics(
        oneLineHeight: 36, twoLineHeight: 54, threeLineHeight: 72,
        sectionHeaderHeight: 28, emptyRowHeight: 32, statusLineHeight: 18,
        statusBlockHeight: 26, progressBarHeight: 6, rowSpacing: 4,
        sectionSpacing: 16, topPadding: 10, bottomPadding: 16
    )

    private static func bruteForce(_ leaves: [SidebarGeometryLeaf<Int>], metrics m: SidebarGeometryMetrics)
        -> (frames: [(y: CGFloat, h: CGFloat)], total: CGFloat) {
        guard !leaves.isEmpty else { return ([], 0) }
        var y = m.topPadding
        var frames: [(y: CGFloat, h: CGFloat)] = []
        frames.reserveCapacity(leaves.count)
        for leaf in leaves {
            let h = leaf.rowHeight(with: m)
            frames.append((y, h))
            y += h + leaf.gapAfter(with: m)
        }
        return (frames, y + m.bottomPadding)
    }

    private static func makeLeaf(_ id: Int) -> SidebarGeometryLeaf<Int> {
        let kind: SidebarGeometryLeaf<Int>.Kind = switch id % 6 {
        case 0: .sectionHeader
        case 1, 2: .oneLine
        case 3: .twoLine
        case 4: .threeLine
        default: .fixed(38)
        }
        return SidebarGeometryLeaf(
            id: id,
            kind: kind,
            statusLines: UInt16(id % 3),
            statusBlocks: id % 7 == 0 ? 1 : 0,
            hasProgressBar: id % 5 == 0,
            rowGapAfter: id % 10 != 9,
            sectionGapAfter: id % 10 == 9,
            isNavigable: kind != .sectionHeader,
            isStickyHeader: kind == .sectionHeader
        )
    }

    @Test func exactParityAcrossMutationsAndDensitySwitches() {
        var model = (0..<300).map(Self.makeLeaf)
        var tree = SidebarGeometryTree(model)

        func verify(_ label: String) {
            #expect(tree.count == model.count, "\(label): count")
            for metrics in [Self.compact, SidebarGeometryMetrics(), Self.spacious] {
                let ref = Self.bruteForce(model, metrics: metrics)
                #expect(abs(tree.totalHeight(with: metrics) - ref.total) < 1e-6, "\(label): totalHeight")
                for i in stride(from: 0, to: model.count, by: 7) {
                    let f = tree.frame(at: i, metrics: metrics)
                    #expect(f != nil)
                    #expect(abs((f?.y ?? -1) - ref.frames[i].y) < 1e-6, "\(label): y at \(i)")
                    #expect(abs((f?.height ?? -1) - ref.frames[i].h) < 1e-6, "\(label): h at \(i)")
                    let midY = ref.frames[i].y + ref.frames[i].h * 0.5
                    #expect(tree.index(atY: midY, metrics: metrics) == i, "\(label): hit test \(i)")
                }
            }
            // Navigable lookup parity
            let navIndices = model.indices.filter { model[$0].isNavigable }
            #expect(tree.navigableCount == navIndices.count)
            for k in [0, 1, 8, navIndices.count / 2, navIndices.count - 1] where k < navIndices.count {
                #expect(tree.nthNavigableIndex(k) == navIndices[k], "\(label): nthNavigable \(k)")
            }
            // Sticky header lookup parity
            for probe in [0, 5, 6, 50, model.count - 1] where probe < model.count {
                let expected = (0...probe).reversed().first { model[$0].isStickyHeader }
                #expect(tree.stickyHeaderIndex(atOrBefore: probe) == expected, "\(label): sticky \(probe)")
            }
        }

        verify("initial")

        // Point inserts across leaf and branch boundaries
        for offset in [0, 64, 128, model.count] {
            let item = Self.makeLeaf(10_000 + offset)
            model.insert(item, at: offset)
            tree.insert(item, at: offset)
        }
        verify("after inserts")

        // Point updates
        for pos in [0, 63, 64, 150, model.count - 1] {
            let updated = Self.makeLeaf(20_000 + pos)
            model[pos] = updated
            tree.replace(at: pos, with: updated)
        }
        verify("after updates")

        // Point removals causing B-tree merges
        for _ in 0..<80 {
            let idx = min(35, model.count - 1)
            model.remove(at: idx)
            _ = tree.remove(at: idx)
        }
        verify("after removals")

        // Large group fold/unfold subrange splice
        let spliceRange = 20..<120
        let replacement = (0..<15).map { Self.makeLeaf(30_000 + $0) }
        model.replaceSubrange(spliceRange, with: replacement)
        tree.replaceSubrange(spliceRange, with: replacement)
        verify("after subrange splice")
    }

    @Test func hundredThousandRowDensitySwitchAndVisibleRange() {
        let count = 100_000
        let leaves = (0..<count).map { i in
            SidebarGeometryLeaf<Int>(
                id: i,
                kind: i % 50 == 0 ? .sectionHeader : .oneLine,
                rowGapAfter: i + 1 < count,
                isNavigable: i % 50 != 0,
                isStickyHeader: i % 50 == 0
            )
        }
        var tree = SidebarGeometryTree(leaves)
        #expect(tree.count == count)

        let compactTotal = tree.totalHeight(with: Self.compact)
        let spaciousTotal = tree.totalHeight(with: Self.spacious)
        #expect(spaciousTotal > compactTotal)

        // Mid-list viewport query covers only ~20-40 rows, not 100,000.
        let midY = spaciousTotal * 0.5
        let visible = tree.visibleRange(minY: midY, maxY: midY + 800, metrics: Self.spacious)
        #expect(visible.count > 10 && visible.count < 40)
        #expect(tree.nthNavigableIndex(8) == 9) // Cmd+9 skips index 0 (section header)

        // Point insert & remove at 100,000 rows stays exact.
        let inserted = SidebarGeometryLeaf<Int>(id: 999_999, kind: .twoLine, rowGapAfter: true, isNavigable: true)
        tree.insert(inserted, at: 50_000)
        #expect(tree.count == count + 1)
        #expect(abs(tree.totalHeight(with: Self.spacious) - (spaciousTotal + Self.spacious.twoLineHeight + Self.spacious.rowSpacing)) < 1e-6)
        _ = tree.remove(at: 50_000)
        #expect(tree.count == count)
        #expect(abs(tree.totalHeight(with: Self.spacious) - spaciousTotal) < 1e-6)
    }

    @Test func leadingBlockTopPaddingAndHeavyDeleteRebalancingStayExact() {
        var model = (0..<220).map(Self.makeLeaf)
        var tree = SidebarGeometryTree(model, leadingTopPadding: false)
        #expect(tree.yOffset(at: 0, metrics: Self.spacious) == 0)
        let expected0 = Self.bruteForce(model, metrics: Self.spacious).total - Self.spacious.topPadding
        #expect(abs(tree.totalHeight(with: Self.spacious) - expected0) < 1e-6)

        // Delete 210 elements from varying positions to exercise borrow, merge, and root collapse.
        for step in 0..<210 {
            let idx = (step * 7) % model.count
            model.remove(at: idx)
            _ = tree.remove(at: idx)
        }
        #expect(tree.count == 10)
        let ref = Self.bruteForce(model, metrics: Self.spacious)
        #expect(abs(tree.totalHeight(with: Self.spacious) - (ref.total - Self.spacious.topPadding)) < 1e-6)
        for i in model.indices {
            let f = tree.frame(at: i, metrics: Self.spacious)
            #expect(abs((f?.y ?? -1) - (ref.frames[i].y - Self.spacious.topPadding)) < 1e-6)
        }
    }

    @Test func nonDyadicFractionalMetricsBitExactFrameAndForEachFrameParity() {
        let fractional = SidebarGeometryMetrics(
            oneLineHeight: 29.3, twoLineHeight: 43.7, threeLineHeight: 58.1,
            sectionHeaderHeight: 23.3, emptyRowHeight: 27.9, statusLineHeight: 13.7,
            statusBlockHeight: 4.3, progressBarHeight: 7.1, rowSpacing: 2.1,
            sectionSpacing: 11.7, topPadding: 6.1, bottomPadding: 12.3
        )
        let leaves = (0..<300).map(Self.makeLeaf)
        let tree = SidebarGeometryTree(leaves)
        var swept: [(y: CGFloat, h: CGFloat)] = []
        swept.reserveCapacity(leaves.count)
        tree.forEachFrame(metrics: fractional) { _, y, h in swept.append((y, h)) }
        #expect(swept.count == leaves.count)
        for i in leaves.indices {
            let f = tree.frame(at: i, metrics: fractional)
            #expect(f?.y == swept[i].y, "bit-exact y mismatch at \(i)")
            #expect(f?.height == swept[i].h, "bit-exact height mismatch at \(i)")
            #expect(tree.yOffset(at: i, metrics: fractional) == swept[i].y, "bit-exact yOffset mismatch at \(i)")
            let midY = swept[i].y + swept[i].h * 0.5
            #expect(tree.index(atY: midY, metrics: fractional) == i, "hit test mismatch at \(i)")
            let band = tree.visibleRange(minY: swept[i].y, maxY: swept[i].y + swept[i].h, metrics: fractional)
            #expect(band.contains(i), "visibleRange missed row \(i)")
        }
    }
}
