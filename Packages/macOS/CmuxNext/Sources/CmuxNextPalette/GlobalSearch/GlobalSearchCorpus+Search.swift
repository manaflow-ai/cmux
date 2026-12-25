import Foundation

extension GlobalSearchCorpus {
    nonisolated struct ParsedWord: Sendable {
        let string: String
        let bytes: [UInt8]
        let isFlatASCII: Bool
        let hasUpperASCII: Bool

        init(_ word: String) {
            self.string = word
            var copy = word
            let parsed: ([UInt8], Bool, Bool) = copy.withUTF8 { buf in
                var flat = !buf.isEmpty
                var hasUpper = false
                for b in buf {
                    if b >= 0x80 || b == 0 || b == 0x0D { flat = false }
                    if b >= 0x41 && b <= 0x5A { hasUpper = true }
                }
                return (flat ? Array(buf) : [], flat, hasUpper)
            }
            self.bytes = parsed.0
            self.isFlatASCII = parsed.1
            self.hasUpperASCII = parsed.2
        }
    }

    /// The tabs matching every word, at most `limit`: a word may match the
    /// title and the rest one line of the tab's text. Tabs whose title
    /// holds every word come first, then the others in source order.
    @concurrent package func hits(_ words: [String], limit: Int = GlobalSearchCorpus.limit) async -> (hits: [Hit], limited: Bool) {
        guard !words.isEmpty else { return ([], false) }
        let parsedWords = words.map(ParsedWord.init)
        let allWordsFlatASCII = parsedWords.allSatisfy(\.isFlatASCII)

        var titled: [Hit] = []
        var others: [Hit] = []
        var remaining: [ParsedWord] = []
        remaining.reserveCapacity(parsedWords.count)

        for document in documents {
            if Task.isCancelled { break }
            if titled.count > limit { break }

            remaining.removeAll(keepingCapacity: true)
            if document.titleIsFlatASCII {
                var titleCopy = document.loweredTitle
                titleCopy.withUTF8 { titleBuf in
                    let titleBase = titleBuf.baseAddress
                    let titleLen = titleBuf.count
                    for word in parsedWords {
                        let found: Bool
                        if word.isFlatASCII {
                            if let titleBase, !word.hasUpperASCII {
                                found = word.bytes.withUnsafeBufferPointer { wb in
                                    guard let wbBase = wb.baseAddress else { return false }
                                    return GlobalSearchText.findBytes(
                                        in: titleBase, length: titleLen, needle: wbBase, needleLength: wb.count
                                    ) != nil
                                }
                            } else {
                                found = false
                            }
                        } else {
                            found = document.loweredTitle.contains(word.string)
                        }
                        if !found { remaining.append(word) }
                    }
                }
            } else {
                for word in parsedWords where !document.loweredTitle.contains(word.string) {
                    remaining.append(word)
                }
            }

            if !remaining.isEmpty && titled.count + others.count > limit { continue }

            var best: (line: String, origin: Origin)?
            var count = 0
            let needs = remaining.isEmpty ? parsedWords : remaining
            let needsFlatASCII = remaining.isEmpty ? allWordsFlatASCII : needs.allSatisfy(\.isFlatASCII)
            for text in document.texts {
                let matched = text.match(needs: needs, allFlatASCII: needsFlatASCII)
                if matched.count > 0 {
                    if best == nil, let idx = matched.newestIndex {
                        best = (text.lines[idx], text.origin)
                    }
                    count += matched.count
                }
            }
            if remaining.isEmpty {
                titled.append(Hit(tabID: document.tabID, line: best?.line, origin: best?.origin, count: count, titleMatched: true))
            } else if let best {
                others.append(Hit(tabID: document.tabID, line: best.line, origin: best.origin, count: count, titleMatched: false))
            }
        }
        let limited = titled.count + others.count > limit
        if titled.count >= limit { return (Array(titled.prefix(limit)), limited) }
        var result = titled
        let needOthers = min(others.count, limit - result.count)
        if needOthers > 0 { result.append(contentsOf: others.prefix(needOthers)) }
        return (result, limited)
    }

    /// `line` cut to about `before` characters ahead of the first word and
    /// `after` from it, with an ellipsis where it was cut.
    package static func snippet(_ line: String, words: [String], before: Int = 48, after: Int = 110) -> String {
        var lineCopy = line
        let fast: String? = lineCopy.withUTF8 { lineBuf in
            guard GlobalSearchText.isSafeASCII(lineBuf), let lineBase = lineBuf.baseAddress else {
                return lineBuf.isEmpty ? "" : nil
            }
            let lineLen = lineBuf.count
            var matchPos: Int?
            for word in words {
                var wordCopy = word
                let wordMatch: Int?? = wordCopy.withUTF8 { wb in
                    guard GlobalSearchText.isSafeASCII(wb) else { return nil }
                    guard let wbBase = wb.baseAddress else { return .some(nil) }
                    return .some(GlobalSearchText.findCaseInsensitiveASCII(
                        base: lineBase, length: lineLen, needle: wbBase, needleLength: wb.count
                    ))
                }
                guard let resolved = wordMatch else { return nil }
                if let pos = resolved {
                    matchPos = pos
                    break
                }
            }
            guard let pos = matchPos else {
                if lineLen > before + after {
                    let prefixLen = max(0, before + after)
                    return String(decoding: UnsafeBufferPointer(rebasing: lineBuf[0..<prefixLen]), as: UTF8.self) + "…"
                }
                return line
            }
            let start = max(0, pos - before)
            let end = min(lineLen, pos + after)
            if start == 0 && end == lineLen { return line }
            let slice = String(decoding: UnsafeBufferPointer(rebasing: lineBuf[start..<end]), as: UTF8.self)
            return (start > 0 ? "…" : "") + slice + (end < lineLen ? "…" : "")
        }
        if let fast { return fast }

        for word in words {
            if let range = line.range(of: word, options: .caseInsensitive) {
                let start = line.index(range.lowerBound, offsetBy: -before, limitedBy: line.startIndex) ?? line.startIndex
                let end = line.index(range.lowerBound, offsetBy: after, limitedBy: line.endIndex) ?? line.endIndex
                return (start > line.startIndex ? "…" : "") + line[start..<end] + (end < line.endIndex ? "…" : "")
            }
        }
        return line.count > before + after ? String(line.prefix(before + after)) + "…" : line
    }

    /// The word Find highlights: the first query word in the line, as typed there.
    package static func needle(in line: String, words: [String]) -> String {
        guard let firstWord = words.first else { return "" }
        var lineCopy = line
        let fast: String? = lineCopy.withUTF8 { lineBuf in
            guard GlobalSearchText.isSafeASCII(lineBuf), let lineBase = lineBuf.baseAddress else { return nil }
            let lineLen = lineBuf.count
            for word in words {
                var wordCopy = word
                let found: (Int, Int)?? = wordCopy.withUTF8 { wb in
                    guard GlobalSearchText.isSafeASCII(wb) else { return nil }
                    guard let wbBase = wb.baseAddress else { return .some(nil) }
                    if let pos = GlobalSearchText.findCaseInsensitiveASCII(
                        base: lineBase, length: lineLen, needle: wbBase, needleLength: wb.count
                    ) {
                        return .some((pos, wb.count))
                    }
                    return .some(nil)
                }
                guard let resolved = found else { return nil }
                if let (pos, len) = resolved {
                    return String(decoding: UnsafeBufferPointer(rebasing: lineBuf[pos..<(pos + len)]), as: UTF8.self)
                }
            }
            return firstWord
        }
        if let fast { return fast }

        for word in words {
            if let range = line.range(of: word, options: .caseInsensitive) {
                return String(line[range])
            }
        }
        return firstWord
    }
}

extension GlobalSearchCorpus.Content {
    /// Returns the newest matching line index and total matching line count for `needs`.
    nonisolated func match(needs: [GlobalSearchCorpus.ParsedWord], allFlatASCII: Bool) -> (newestIndex: Int?, count: Int) {
        guard !lines.isEmpty else { return (nil, 0) }
        for word in needs where word.string.isEmpty { return (nil, 0) }

        if allFlatASCII {
            for word in needs where word.hasUpperASCII { return (nil, 0) }
            var count = 0
            var newestIndex = -1

            if !flatLineIndices.isEmpty {
                var anchorIdx = 0
                for i in 1..<needs.count where needs[i].bytes.count > needs[anchorIdx].bytes.count {
                    anchorIdx = i
                }
                let anchor = needs[anchorIdx].bytes
                let otherCount = needs.count - 1

                flatBuffer.withUnsafeBufferPointer { hayBuf in
                    flatStarts.withUnsafeBufferPointer { startsBuf in
                        flatLineIndices.withUnsafeBufferPointer { lineIdxBuf in
                            anchor.withUnsafeBufferPointer { anchorBuf in
                                guard let base = hayBuf.baseAddress, let anchorBase = anchorBuf.baseAddress else { return }
                                let total = hayBuf.count
                                let anchorLen = anchorBuf.count
                                let slotCount = lineIdxBuf.count
                                var offset = 0
                                var nextSlot = 0
                                while offset + anchorLen <= total {
                                    guard let rel = GlobalSearchText.findBytes(
                                        in: base + offset,
                                        length: total - offset,
                                        needle: anchorBase,
                                        needleLength: anchorLen
                                    ) else { break }
                                    let at = offset + rel
                                    let slot = Self.findSlot(at: UInt32(at), starts: startsBuf, from: nextSlot, count: slotCount)
                                    let lineStart = Int(startsBuf[slot])
                                    let lineEnd = Int(startsBuf[slot + 1]) - 1
                                    let lineLen = lineEnd - lineStart
                                    var matched = true
                                    if otherCount > 0 {
                                        for i in 0..<needs.count where i != anchorIdx {
                                            let ok = needs[i].bytes.withUnsafeBufferPointer { nb in
                                                guard let nbBase = nb.baseAddress else { return false }
                                                return GlobalSearchText.findBytes(
                                                    in: base + lineStart,
                                                    length: lineLen,
                                                    needle: nbBase,
                                                    needleLength: nb.count
                                                ) != nil
                                            }
                                            if !ok {
                                                matched = false
                                                break
                                            }
                                        }
                                    }
                                    if matched {
                                        count += 1
                                        newestIndex = Int(lineIdxBuf[slot])
                                    }
                                    nextSlot = slot + 1
                                    offset = lineEnd + 1
                                }
                            }
                        }
                    }
                }
            }

            for entry in unicodeLines.reversed() {
                if needs.allSatisfy({ entry.lowered.contains($0.string) }) {
                    if entry.index > newestIndex { newestIndex = entry.index }
                    count += 1
                }
            }
            return (newestIndex >= 0 ? newestIndex : nil, count)
        }

        var count = 0
        var newestIndex: Int?
        var uPos = unicodeLines.count - 1
        var fPos = flatLineIndices.count - 1
        for index in lines.indices.reversed() {
            let loweredLine: String
            if uPos >= 0 && unicodeLines[uPos].index == index {
                loweredLine = unicodeLines[uPos].lowered
                uPos -= 1
            } else if fPos >= 0 && Int(flatLineIndices[fPos]) == index {
                let s = Int(flatStarts[fPos]), e = Int(flatStarts[fPos + 1]) - 1
                loweredLine = flatBuffer.withUnsafeBufferPointer { buf in
                    String(decoding: UnsafeBufferPointer(rebasing: buf[s..<e]), as: UTF8.self)
                }
                fPos -= 1
            } else {
                loweredLine = lines[index].lowercased()
            }
            if needs.allSatisfy({ loweredLine.contains($0.string) }) {
                if newestIndex == nil { newestIndex = index }
                count += 1
            }
        }
        return (newestIndex, count)
    }

    @inline(__always)
    private nonisolated static func findSlot(at offset: UInt32, starts: UnsafeBufferPointer<UInt32>, from startSlot: Int, count: Int) -> Int {
        if startSlot + 1 < count, offset < starts[startSlot + 1] { return startSlot }
        var lo = startSlot
        var step = 1
        var hi = lo + step
        while hi < count && starts[hi] <= offset {
            lo = hi
            step &<<= 1
            hi = lo + step
        }
        if hi >= count { hi = count - 1 }
        while lo < hi {
            let mid = (lo + hi + 1) >> 1
            if starts[mid] <= offset { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }
}
