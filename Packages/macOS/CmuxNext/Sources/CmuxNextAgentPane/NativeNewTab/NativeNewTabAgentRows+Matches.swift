import Foundation

nonisolated extension NativeNewTabSources {
    /// The known folders `path` finds, best first: for a path, the folders under it (itself first);
    /// for a word, those whose name starts with it, then those with a word of it; empty, the recent ones.
    func matches(_ path: String, prefoldedPathNeedle: NativeNewTabNeedle?, index: NativeNewTabIndex?) -> [String] {
        let cap = Self.maximumStarts
        if path.isEmpty {
            var out: [String] = []
            out.reserveCapacity(cap)
            if let index {
                for folder in index.normalizedFolders {
                    if !out.contains(folder) {
                        out.append(folder)
                        if out.count == cap { break }
                    }
                }
            } else {
                for raw in folders {
                    let folder = NativeNewTabText.stripSingleTrailingSlash(raw)
                    if folder == home { continue }
                    if !out.contains(folder) {
                        out.append(folder)
                        if out.count == cap { break }
                    }
                }
            }
            return out
        }

        var b3: [String] = []
        var b2: [String] = []
        b3.reserveCapacity(cap)
        b2.reserveCapacity(cap)

        if Self.isPath(path) {
            let expanded = Self.expand(path, home: home)
            let fullNeedle = NativeNewTabNeedle(trimmedQuery: expanded)
            let bareString = NativeNewTabText.stripSingleTrailingSlash(expanded)
            let bareNeedle = bareString == expanded ? fullNeedle : NativeNewTabNeedle(trimmedQuery: bareString)

            if let index, fullNeedle.isSafeASCII && bareNeedle.isSafeASCII {
                index.bytes.withUnsafeBufferPointer { hayBuf in
                    fullNeedle.asciiBytes.withUnsafeBufferPointer { fullBuf in
                        bareNeedle.asciiBytes.withUnsafeBufferPointer { bareBuf in
                            guard let fullBase = fullBuf.baseAddress, let bareBase = bareBuf.baseAddress else { return }
                            let hayBase = hayBuf.baseAddress
                            for i in index.normalizedFolders.indices {
                                let span = index.folderPathSpans[i]
                                if index.spanEquals(span, needle: bareNeedle, nBase: bareBase, nLen: bareNeedle.charCount, hayBuf: hayBase) {
                                    let folder = index.normalizedFolders[i]
                                    if !b3.contains(folder) {
                                        b3.append(folder)
                                        if b3.count == cap { break }
                                    }
                                } else if b3.count + b2.count < cap,
                                          index.spanHasPrefix(span, prefix: fullNeedle, pBase: fullBase, pLen: fullNeedle.charCount, hayBuf: hayBase) {
                                    let folder = index.normalizedFolders[i]
                                    if !b2.contains(folder) { b2.append(folder) }
                                }
                            }
                        }
                    }
                }
            } else {
                let fullLower = fullNeedle.loweredString
                let bareLower = bareNeedle.loweredString
                for raw in folders {
                    let folder = NativeNewTabText.stripSingleTrailingSlash(raw)
                    if folder == home { continue }
                    if fullNeedle.isSafeASCII && bareNeedle.isSafeASCII {
                        if NativeNewTabText.equalsFoldedASCII(folder, lowerASCII: bareNeedle.asciiBytes) {
                            if !b3.contains(folder) {
                                b3.append(folder)
                                if b3.count == cap { break }
                            }
                        } else if b3.count + b2.count < cap,
                                  NativeNewTabText.hasPrefixFoldedASCII(folder, lowerASCII: fullNeedle.asciiBytes) {
                            if !b2.contains(folder) { b2.append(folder) }
                        }
                    } else {
                        let hay = folder.lowercased()
                        if hay == bareLower {
                            if !b3.contains(folder) {
                                b3.append(folder)
                                if b3.count == cap { break }
                            }
                        } else if b3.count + b2.count < cap, hay.hasPrefix(fullLower) {
                            if !b2.contains(folder) { b2.append(folder) }
                        }
                    }
                }
            }
        } else {
            let needle = prefoldedPathNeedle ?? NativeNewTabNeedle(trimmedQuery: path)
            if let index, needle.isSafeASCII {
                index.bytes.withUnsafeBufferPointer { hayBuf in
                    needle.asciiBytes.withUnsafeBufferPointer { nBuf in
                        guard let nBase = nBuf.baseAddress else { return }
                        let hayBase = hayBuf.baseAddress
                        let nLen = needle.charCount
                        let firstByte = needle.firstByte
                        let allowSub = needle.allowSubstring
                        for i in index.normalizedFolders.indices {
                            let minScore = (b3.count + b2.count >= cap) ? 3 : 2
                            let s = index.scoreSpan(index.folderNameSpans[i], needle: needle, nBase: nBase, nLen: nLen,
                                                    firstByte: firstByte, allowSub: allowSub, hayBuf: hayBase, minScore: minScore)
                            if s == 3 {
                                let folder = index.normalizedFolders[i]
                                if !b3.contains(folder) {
                                    b3.append(folder)
                                    if b3.count == cap { break }
                                }
                            } else if s == 2 && b3.count + b2.count < cap {
                                let folder = index.normalizedFolders[i]
                                if !b2.contains(folder) { b2.append(folder) }
                            }
                        }
                    }
                }
            } else {
                for raw in folders {
                    let folder = NativeNewTabText.stripSingleTrailingSlash(raw)
                    if folder == home { continue }
                    let minScore = (b3.count + b2.count >= cap) ? 3 : 2
                    let s = NativeNewTabText.basenameScore(needle, inPath: folder, minScore: minScore)
                    if s == 3 {
                        if !b3.contains(folder) {
                            b3.append(folder)
                            if b3.count == cap { break }
                        }
                    } else if s == 2 && b3.count + b2.count < cap {
                        if !b2.contains(folder) { b2.append(folder) }
                    }
                }
            }
        }

        if b3.count >= cap { return b3 }
        let rem = cap - b3.count
        if b2.isEmpty { return b3 }
        b3.append(contentsOf: b2.prefix(rem))
        return b3
    }
}
