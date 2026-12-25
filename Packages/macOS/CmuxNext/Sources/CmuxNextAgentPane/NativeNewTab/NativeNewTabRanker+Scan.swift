nonisolated extension NativeNewTabRanker {
    static func scanCold(
        category: Category, omnibar: AgentPaneOmnibar, needle: NativeNewTabNeedle,
        room: Int, total3: Int, total2: Int, total1: Int
    ) -> CategoryBuckets {
        var buckets = CategoryBuckets(category: category)
        let max3 = room - total3
        var need2 = max(0, max3 - total2)
        var need1 = max(0, max3 - total2 - total1)

        @inline(__always)
        func record(_ idx: Int, _ s: Int) -> Bool {
            if s == 3 {
                buckets.b3.append(idx)
                if buckets.b3.count == max3 { return true }
                let remAfter3 = max3 - buckets.b3.count
                let avail2 = max(0, remAfter3 - total2 - buckets.b2.count)
                if need2 > avail2 { need2 = avail2 }
                let avail1 = max(0, remAfter3 - total2 - buckets.b2.count - total1 - buckets.b1.count)
                if need1 > avail1 { need1 = avail1 }
            } else if s == 2 && need2 > 0 {
                buckets.b2.append(idx)
                need2 -= 1
                let avail1 = max(0, max3 - buckets.b3.count - total2 - buckets.b2.count - total1 - buckets.b1.count)
                if need1 > avail1 { need1 = avail1 }
            } else if s == 1 && need1 > 0 {
                buckets.b1.append(idx)
                need1 -= 1
            }
            return false
        }

        switch category {
        case .tabs:
            for idx in omnibar.tabs.indices {
                let minScore = need1 > 0 ? 1 : (need2 > 0 ? 2 : 3)
                let tab = omnibar.tabs[idx]
                let s = score3Fields(needle, tab.title, tab.detail, tab.workspace, minScore: minScore)
                if s >= minScore && record(idx, s) { break }
            }
        case .workspaces:
            for idx in omnibar.workspaces.indices {
                let minScore = need1 > 0 ? 1 : (need2 > 0 ? 2 : 3)
                let ws = omnibar.workspaces[idx]
                let s = score2Fields(needle, ws.name, ws.detail, minScore: minScore)
                if s >= minScore && record(idx, s) { break }
            }
        case .history:
            for idx in omnibar.history.indices {
                let minScore = need1 > 0 ? 1 : (need2 > 0 ? 2 : 3)
                let page = omnibar.history[idx]
                let s = scoreOptional2Fields(needle, page.title, page.url, minScore: minScore)
                if s >= minScore && record(idx, s) { break }
            }
        case .bookmarks:
            for idx in omnibar.bookmarks.indices {
                let minScore = need1 > 0 ? 1 : (need2 > 0 ? 2 : 3)
                let bm = omnibar.bookmarks[idx]
                let s = scoreOptional2Fields(needle, bm.title, bm.url, minScore: minScore)
                if s >= minScore && record(idx, s) { break }
            }
        case .actions:
            for idx in omnibar.actions.indices {
                let minScore = need1 > 0 ? 1 : (need2 > 0 ? 2 : 3)
                let action = omnibar.actions[idx]
                let s = scoreAction(needle, title: action.title, keywords: action.keywords, minScore: minScore)
                if s >= minScore && record(idx, s) { break }
            }
        }
        return buckets
    }

    static func scanIndexed(
        category: Category, index: NativeNewTabIndex, needle: NativeNewTabNeedle,
        nBase: UnsafePointer<UInt8>, nLen: Int, firstByte: UInt8, allowSub: Bool, hayBase: UnsafePointer<UInt8>?,
        room: Int, total3: Int, total2: Int, total1: Int
    ) -> CategoryBuckets {
        var buckets = CategoryBuckets(category: category)
        let max3 = room - total3
        var need2 = max(0, max3 - total2)
        var need1 = max(0, max3 - total2 - total1)

        @inline(__always)
        func scoreSpan(_ span: NativeNewTabIndex.Span, minScore: Int) -> Int {
            index.scoreSpan(span, needle: needle, nBase: nBase, nLen: nLen,
                            firstByte: firstByte, allowSub: allowSub, hayBuf: hayBase, minScore: minScore)
        }

        @inline(__always)
        func record(_ idx: Int, _ s: Int) -> Bool {
            if s == 3 {
                buckets.b3.append(idx)
                if buckets.b3.count == max3 { return true }
                let remAfter3 = max3 - buckets.b3.count
                let avail2 = max(0, remAfter3 - total2 - buckets.b2.count)
                if need2 > avail2 { need2 = avail2 }
                let avail1 = max(0, remAfter3 - total2 - buckets.b2.count - total1 - buckets.b1.count)
                if need1 > avail1 { need1 = avail1 }
            } else if s == 2 && need2 > 0 {
                buckets.b2.append(idx)
                need2 -= 1
                let avail1 = max(0, max3 - buckets.b3.count - total2 - buckets.b2.count - total1 - buckets.b1.count)
                if need1 > avail1 { need1 = avail1 }
            } else if s == 1 && need1 > 0 {
                buckets.b1.append(idx)
                need1 -= 1
            }
            return false
        }

        switch category {
        case .tabs:
            for idx in index.tabs.indices {
                let minScore = need1 > 0 ? 1 : (need2 > 0 ? 2 : 3)
                let entry = index.tabs[idx]
                var best = scoreSpan(entry.title, minScore: minScore)
                if best < 3 {
                    let s2 = scoreSpan(entry.detail, minScore: max(minScore, best + 1))
                    if s2 > best { best = s2 }
                }
                if best < 3 {
                    let s3 = scoreSpan(entry.workspace, minScore: max(minScore, best + 1))
                    if s3 > best { best = s3 }
                }
                if best >= minScore && record(idx, best) { break }
            }
        case .workspaces:
            for idx in index.workspaces.indices {
                let minScore = need1 > 0 ? 1 : (need2 > 0 ? 2 : 3)
                let entry = index.workspaces[idx]
                var best = scoreSpan(entry.name, minScore: minScore)
                if best < 3 {
                    let s2 = scoreSpan(entry.detail, minScore: max(minScore, best + 1))
                    if s2 > best { best = s2 }
                }
                if best >= minScore && record(idx, best) { break }
            }
        case .history:
            for idx in index.history.indices {
                let minScore = need1 > 0 ? 1 : (need2 > 0 ? 2 : 3)
                let entry = index.history[idx]
                var best = scoreSpan(entry.title, minScore: minScore)
                if best < 3 {
                    let s2 = scoreSpan(entry.url, minScore: max(minScore, best + 1))
                    if s2 > best { best = s2 }
                }
                if best >= minScore && record(idx, best) { break }
            }
        case .bookmarks:
            for idx in index.bookmarks.indices {
                let minScore = need1 > 0 ? 1 : (need2 > 0 ? 2 : 3)
                let entry = index.bookmarks[idx]
                var best = scoreSpan(entry.title, minScore: minScore)
                if best < 3 {
                    let s2 = scoreSpan(entry.url, minScore: max(minScore, best + 1))
                    if s2 > best { best = s2 }
                }
                if best >= minScore && record(idx, best) { break }
            }
        case .actions:
            for idx in index.actions.indices {
                let minScore = need1 > 0 ? 1 : (need2 > 0 ? 2 : 3)
                let entry = index.actions[idx]
                var best = scoreSpan(entry.title, minScore: minScore)
                if best < 3 && entry.keywordCount > 0 {
                    let start = Int(entry.keywordStart)
                    let end = start + Int(entry.keywordCount)
                    var k = start
                    while k < end {
                        let s = scoreSpan(index.actionKeywords[k], minScore: max(minScore, best + 1))
                        if s == 3 { best = 3; break }
                        if s > best { best = s }
                        k += 1
                    }
                }
                if best >= minScore && record(idx, best) { break }
            }
        }
        return buckets
    }

    @inline(__always)
    static func score2Fields(_ needle: NativeNewTabNeedle, _ first: String, _ second: String?, minScore: Int) -> Int {
        var best = NativeNewTabText.matchScore(needle, in: first, minScore: minScore)
        if best == 3 { return 3 }
        if let second {
            let s = NativeNewTabText.matchScore(needle, in: second, minScore: max(minScore, best + 1))
            if s > best { best = s }
        }
        return best
    }

    @inline(__always)
    static func scoreOptional2Fields(_ needle: NativeNewTabNeedle, _ first: String?, _ second: String, minScore: Int) -> Int {
        var best = 0
        if let first {
            best = NativeNewTabText.matchScore(needle, in: first, minScore: minScore)
            if best == 3 { return 3 }
        }
        let s = NativeNewTabText.matchScore(needle, in: second, minScore: max(minScore, best + 1))
        return s > best ? s : best
    }

    @inline(__always)
    static func score3Fields(_ needle: NativeNewTabNeedle, _ first: String, _ second: String?, _ third: String?, minScore: Int) -> Int {
        var best = NativeNewTabText.matchScore(needle, in: first, minScore: minScore)
        if best == 3 { return 3 }
        if let second {
            let s = NativeNewTabText.matchScore(needle, in: second, minScore: max(minScore, best + 1))
            if s == 3 { return 3 }
            if s > best { best = s }
        }
        if let third {
            let s = NativeNewTabText.matchScore(needle, in: third, minScore: max(minScore, best + 1))
            if s > best { best = s }
        }
        return best
    }

    @inline(__always)
    static func scoreAction(_ needle: NativeNewTabNeedle, title: String, keywords: [String], minScore: Int) -> Int {
        var best = NativeNewTabText.matchScore(needle, in: title, minScore: minScore)
        if best == 3 { return 3 }
        for keyword in keywords {
            let s = NativeNewTabText.matchScore(needle, in: keyword, minScore: max(minScore, best + 1))
            if s == 3 { return 3 }
            if s > best { best = s }
        }
        return best
    }
}
