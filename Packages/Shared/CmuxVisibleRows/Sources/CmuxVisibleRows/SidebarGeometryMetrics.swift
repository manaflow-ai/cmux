public import CoreGraphics
import Foundation

/// Density scalar weights used to evaluate a parametric ``SidebarGeometryTree`` in O(1).
/// Changing density or text scale replaces only this small value type — zero tree mutations
/// and zero O(W) coordinate shifts across 1,000,000+ rows.
public struct SidebarGeometryMetrics: Equatable, Hashable, Sendable {
    public var oneLineHeight: CGFloat
    public var twoLineHeight: CGFloat
    public var threeLineHeight: CGFloat
    public var sectionHeaderHeight: CGFloat
    public var emptyRowHeight: CGFloat
    public var statusLineHeight: CGFloat
    public var statusBlockHeight: CGFloat
    public var progressBarHeight: CGFloat
    public var rowSpacing: CGFloat
    public var sectionSpacing: CGFloat
    public var topPadding: CGFloat
    public var bottomPadding: CGFloat

    public init(
        oneLineHeight: CGFloat = 30,
        twoLineHeight: CGFloat = 46,
        threeLineHeight: CGFloat = 62,
        sectionHeaderHeight: CGFloat = 24,
        emptyRowHeight: CGFloat = 28,
        statusLineHeight: CGFloat = 16,
        statusBlockHeight: CGFloat = 22,
        progressBarHeight: CGFloat = 6,
        rowSpacing: CGFloat = 2,
        sectionSpacing: CGFloat = 12,
        topPadding: CGFloat = 6,
        bottomPadding: CGFloat = 12
    ) {
        self.oneLineHeight = oneLineHeight
        self.twoLineHeight = twoLineHeight
        self.threeLineHeight = threeLineHeight
        self.sectionHeaderHeight = sectionHeaderHeight
        self.emptyRowHeight = emptyRowHeight
        self.statusLineHeight = statusLineHeight
        self.statusBlockHeight = statusBlockHeight
        self.progressBarHeight = progressBarHeight
        self.rowSpacing = rowSpacing
        self.sectionSpacing = sectionSpacing
        self.topPadding = topPadding
        self.bottomPadding = bottomPadding
    }
}

/// Parametric geometry descriptor for one logical sidebar row stored in ``SidebarGeometryTree``.
public struct SidebarGeometryLeaf<ID: Hashable & Sendable>: Equatable, Hashable, Sendable {
    public enum Kind: Equatable, Hashable, Sendable {
        case oneLine
        case twoLine
        case threeLine
        case sectionHeader
        case emptyRow
        case fixed(CGFloat)
    }

    public var id: ID
    public var kind: Kind
    public var statusLines: UInt16
    public var statusBlocks: UInt16
    public var hasProgressBar: Bool
    /// Extra fixed adjustment (e.g. bespoke block or custom spacing delta).
    public var fixedDelta: CGFloat
    /// Gap immediately following this row.
    public var rowGapAfter: Bool
    public var sectionGapAfter: Bool
    /// Extra fixed gap immediately following this row (e.g. drop gap or chat block spacing).
    public var extraGapAfter: CGFloat
    public var isNavigable: Bool
    public var isStickyHeader: Bool

    public init(
        id: ID,
        kind: Kind,
        statusLines: UInt16 = 0,
        statusBlocks: UInt16 = 0,
        hasProgressBar: Bool = false,
        fixedDelta: CGFloat = 0,
        rowGapAfter: Bool = false,
        sectionGapAfter: Bool = false,
        extraGapAfter: CGFloat = 0,
        isNavigable: Bool = false,
        isStickyHeader: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.statusLines = statusLines
        self.statusBlocks = statusBlocks
        self.hasProgressBar = hasProgressBar
        self.fixedDelta = fixedDelta
        self.rowGapAfter = rowGapAfter
        self.sectionGapAfter = sectionGapAfter
        self.extraGapAfter = extraGapAfter
        self.isNavigable = isNavigable
        self.isStickyHeader = isStickyHeader
    }

    /// Own row height (excluding trailing gap) under `m`.
    public func rowHeight(with m: SidebarGeometryMetrics) -> CGFloat {
        let base: CGFloat = switch kind {
        case .oneLine: m.oneLineHeight
        case .twoLine: m.twoLineHeight
        case .threeLine: m.threeLineHeight
        case .sectionHeader: m.sectionHeaderHeight
        case .emptyRow: m.emptyRowHeight
        case .fixed(let h): h
        }
        let status = CGFloat(statusLines) * m.statusLineHeight
            + (hasProgressBar ? m.progressBarHeight : 0)
            + CGFloat(statusBlocks) * m.statusBlockHeight
        return (base + status) + fixedDelta
    }

    /// Trailing gap immediately following this row under `m`.
    public func gapAfter(with m: SidebarGeometryMetrics) -> CGFloat {
        (rowGapAfter ? m.rowSpacing : 0) + (sectionGapAfter ? m.sectionSpacing : 0) + extraGapAfter
    }

    /// Own height plus trailing gap under `m`.
    public func totalSpan(with m: SidebarGeometryMetrics) -> CGFloat {
        rowHeight(with: m) + gapAfter(with: m)
    }
}
