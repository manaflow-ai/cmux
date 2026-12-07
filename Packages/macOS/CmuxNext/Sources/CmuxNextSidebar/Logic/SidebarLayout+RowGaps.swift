import CoreGraphics

nonisolated extension SidebarLayout {
    static func padRowGaps(_ gaps: inout [UInt8], to count: Int, sectionGapAt idx: Int? = nil) {
        while gaps.count < count { gaps.append(1) }
        if let idx, idx < gaps.count { gaps[idx] |= 2 }
    }

    static func recordSectionGap(_ gaps: inout [UInt8], count: Int, firstSection: Bool, afterBlock: CGFloat?) {
        padRowGaps(&gaps, to: count)
        guard !firstSection, count > 0, count <= gaps.count else { return }
        if afterBlock == nil {
            gaps[count - 1] |= 2
        } else if let after = afterBlock, after > 0 {
            gaps[count - 1] |= 1
        }
    }

    mutating func spliceRowGaps(_ range: Range<Int>, replacedWithCount newCount: Int) {
        guard rowGaps.count == rows.count else {
            rowGaps.removeAll(keepingCapacity: false)
            return
        }
        let trailingSectionBit: UInt8 = range.isEmpty ? 0 : (rowGaps[range.upperBound - 1] & 2)
        rowGaps.replaceSubrange(range, with: repeatElement(UInt8(1), count: newCount))
        let lastAffected = range.lowerBound + newCount - 1
        if trailingSectionBit != 0, lastAffected >= 0, lastAffected < rowGaps.count {
            rowGaps[lastAffected] |= trailingSectionBit
        }
    }
}
