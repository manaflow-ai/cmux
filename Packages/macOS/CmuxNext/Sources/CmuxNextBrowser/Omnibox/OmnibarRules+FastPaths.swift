import Foundation

nonisolated extension OmnibarRules {
    static func fastASCIIInlineCompletion(for row: BrowserSuggestion, typed: String) -> String?? {
        let isASCII: Bool = typed.utf8.withContiguousStorageIfAvailable { buf in
            BrowserUTF8FastPaths.isSafeASCII(buf)
        } ?? false
        guard isASCII else { return nil }
        let endsWS = typed.utf8.withContiguousStorageIfAvailable { buf in
            BrowserUTF8FastPaths.isWS(buf[buf.count - 1])
        } ?? true
        if endsWS { return .some(nil) }
        let display = BrowserURLDisplay.displayText(for: row.url)
        if !display.isEmpty, let suffix = asciiCompletionSuffix(form: display, typed: typed) {
            return .some(suffix)
        }
        let full = row.url.absoluteString
        if !full.isEmpty {
            let trimSlash = full.utf8.last == 0x2F && row.url.path() == "/"
            let form = trimSlash ? String(full.dropLast()) : full
            if !form.isEmpty, let suffix = asciiCompletionSuffix(form: form, typed: typed) {
                return .some(suffix)
            }
        }
        return .some(nil)
    }

    private static func asciiCompletionSuffix(form: String, typed: String) -> String? {
        let fast: String?? = form.utf8.withContiguousStorageIfAvailable({ fBuf -> String?? in
            guard BrowserUTF8FastPaths.isSafeASCII(fBuf) else { return nil }
            return typed.utf8.withContiguousStorageIfAvailable { tBuf -> String?? in
                let tLen = tBuf.count
                guard fBuf.count > tLen,
                      BrowserUTF8FastPaths.equalsCI(fBuf, 0, tLen, tBuf, 0, tLen) else { return .some(nil) }
                return .some(String(decoding: UnsafeBufferPointer(rebasing: fBuf[tLen..<fBuf.count]), as: UTF8.self))
            } ?? nil
        }) ?? nil
        if let resolved = fast {
            return resolved
        }
        let lowered = typed.lowercased()
        guard form.lowercased().hasPrefix(lowered) && form.count > typed.count else { return nil }
        return String(form.dropFirst(typed.count))
    }

    static func fastASCIIDesiredTLDTarget(for typed: String) -> String?? {
        typed.utf8.withContiguousStorageIfAvailable { buf -> String?? in
            let n = buf.count
            var lo = 0
            while lo < n {
                let b = buf[lo]
                if b >= 0x80 { return nil }
                if !BrowserUTF8FastPaths.isHorizontalWS(b) { break }
                lo += 1
            }
            if lo == n { return .some(nil) }
            var hi = n
            while hi > lo {
                let b = buf[hi - 1]
                if b >= 0x80 { return nil }
                if !BrowserUTF8FastPaths.isHorizontalWS(b) { break }
                hi -= 1
            }
            var hostEnd = hi
            for i in lo..<hi {
                let b = buf[i]
                if b >= 0x80 { return nil }
                if BrowserUTF8FastPaths.isWS(b) || b == 0x3A { return .some(nil) }
                if hostEnd == hi && (b == 0x2F || b == 0x3F || b == 0x23) { hostEnd = i }
            }
            var hostStart = lo
            if BrowserUTF8FastPaths.hasPrefixLowerASCII(buf, start: hostStart, end: hostEnd, "www.") { hostStart += 4 }
            let hostLen = hostEnd - hostStart
            guard hostLen > 0 else { return .some(nil) }
            for i in hostStart..<hostEnd where !(BrowserUTF8FastPaths.isAlnum(buf[i]) || buf[i] == 0x2D) {
                return .some(nil)
            }
            let tailLen = hi - hostEnd
            let total = 8 + hostLen + tailLen
            let built = String(unsafeUninitializedCapacity: total) { out in
                out[0] = 0x77; out[1] = 0x77; out[2] = 0x77; out[3] = 0x2E
                for j in 0..<hostLen { out[4 + j] = BrowserUTF8FastPaths.lower(buf[hostStart + j]) }
                let dot = 4 + hostLen
                out[dot] = 0x2E; out[dot + 1] = 0x63; out[dot + 2] = 0x6F; out[dot + 3] = 0x6D
                for j in 0..<tailLen { out[dot + 4 + j] = buf[hostEnd + j] }
                return total
            }
            return .some(built)
        } ?? nil
    }

    static func fastASCIISingleLine(_ text: String) -> String? {
        text.utf8.withContiguousStorageIfAvailable { buf -> String? in
            var hasNL = false
            for b in buf {
                if b >= 0x80 { return nil }
                if BrowserUTF8FastPaths.isNewline(b) { hasNL = true }
            }
            if !hasNL { return text }
            return String(unsafeUninitializedCapacity: buf.count) { out in
                for i in 0..<buf.count {
                    let b = buf[i]
                    out[i] = BrowserUTF8FastPaths.isNewline(b) ? 0x20 : b
                }
                return buf.count
            }
        } ?? nil
    }

    static func fastASCIISanitizedForPaste(_ text: String) -> String? {
        text.utf8.withContiguousStorageIfAvailable { buf -> String? in
            let n = buf.count
            var lo = -1, hi = 0
            for i in 0..<n {
                let b = buf[i]
                if b >= 0x80 { return nil }
                if !BrowserUTF8FastPaths.isWS(b) {
                    if lo < 0 { lo = i }
                    hi = i + 1
                }
            }
            if lo < 0 { return " " }
            var seenNonLineBreakWS = false, needsLineBreakFixup = false
            var outLen = 0, lineBreakRuns = 0, i = lo
            while i < hi {
                let wStart = i
                while i < hi && !BrowserUTF8FastPaths.isWS(buf[i]) { i += 1 }
                outLen += i - wStart
                guard i < hi else { break }
                let wsStart = i
                var hasLBOrTab = false
                while i < hi && BrowserUTF8FastPaths.isWS(buf[i]) {
                    if buf[i] != 0x20 { hasLBOrTab = true }
                    i += 1
                }
                if hasLBOrTab { needsLineBreakFixup = true; lineBreakRuns += 1 }
                else { seenNonLineBreakWS = true; outLen += i - wsStart }
            }
            if lo == 0 && hi == n && !needsLineBreakFixup { return stripJavascriptSchemes(text) }
            let total = outLen + (seenNonLineBreakWS ? lineBreakRuns : 0)
            let cleaned = String(unsafeUninitializedCapacity: total) { out in
                var dst = 0, k = lo
                while k < hi {
                    while k < hi && !BrowserUTF8FastPaths.isWS(buf[k]) { out[dst] = buf[k]; dst += 1; k += 1 }
                    guard k < hi else { break }
                    let wsStart = k
                    var hasLBOrTab = false
                    while k < hi && BrowserUTF8FastPaths.isWS(buf[k]) {
                        if buf[k] != 0x20 { hasLBOrTab = true }
                        k += 1
                    }
                    if hasLBOrTab {
                        if seenNonLineBreakWS { out[dst] = 0x20; dst += 1 }
                    } else {
                        for j in wsStart..<k { out[dst] = buf[j]; dst += 1 }
                    }
                }
                return dst
            }
            return stripJavascriptSchemes(cleaned)
        } ?? nil
    }

    static func fastASCIIDroppedText(_ text: String) -> String? {
        text.utf8.withContiguousStorageIfAvailable { buf -> String? in
            let n = buf.count
            var outLen = 0, i = 0, needSpace = false, unchanged = true
            while i < n {
                let b = buf[i]
                if b >= 0x80 { return nil }
                if BrowserUTF8FastPaths.isWS(b) {
                    if i == 0 || b != 0x20 { unchanged = false }
                    var run = 0
                    while i < n {
                        let wb = buf[i]
                        if wb >= 0x80 { return nil }
                        if !BrowserUTF8FastPaths.isWS(wb) { break }
                        if wb != 0x20 { unchanged = false }
                        run += 1; i += 1
                    }
                    if run > 1 || i == n { unchanged = false }
                    if outLen > 0 && i < n { needSpace = true }
                } else {
                    if needSpace { outLen += 1; needSpace = false }
                    while i < n {
                        let wb = buf[i]
                        if wb >= 0x80 { return nil }
                        if BrowserUTF8FastPaths.isWS(wb) { break }
                        outLen += 1; i += 1
                    }
                }
            }
            if outLen == 0 { return "" }
            if unchanged { return stripJavascriptSchemes(text) }
            let collapsed = String(unsafeUninitializedCapacity: outLen) { out in
                var dst = 0, k = 0, space = false
                while k < n {
                    if BrowserUTF8FastPaths.isWS(buf[k]) {
                        while k < n && BrowserUTF8FastPaths.isWS(buf[k]) { k += 1 }
                        if dst > 0 && k < n { space = true }
                    } else {
                        if space { out[dst] = 0x20; dst += 1; space = false }
                        while k < n && !BrowserUTF8FastPaths.isWS(buf[k]) { out[dst] = buf[k]; dst += 1; k += 1 }
                    }
                }
                return dst
            }
            return stripJavascriptSchemes(collapsed)
        } ?? nil
    }

    static func fastASCIIStripJavascriptSchemes(_ text: String) -> String? {
        text.utf8.withContiguousStorageIfAvailable { buf -> String? in
            let n = buf.count
            var pos = 0
            var end = n
            while end - pos >= 11 && BrowserUTF8FastPaths.hasPrefixLowerASCII(buf, start: pos, end: end, "javascript:") {
                pos += 11
                while pos < end {
                    let b = buf[pos]
                    if b >= 0x80 { return nil }
                    if !BrowserUTF8FastPaths.isHorizontalWS(b) { break }
                    pos += 1
                }
                while end > pos {
                    let b = buf[end - 1]
                    if b >= 0x80 { return nil }
                    if !BrowserUTF8FastPaths.isHorizontalWS(b) { break }
                    end -= 1
                }
            }
            if pos == 0 && end == n { return text }
            return String(decoding: UnsafeBufferPointer(rebasing: buf[pos..<end]), as: UTF8.self)
        } ?? nil
    }
}
