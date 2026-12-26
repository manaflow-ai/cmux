package import Foundation

/// Zero-ObjC UTF-8 Atom XML scanner for `GmailInboxFeed`.
package nonisolated struct GmailInboxFeedFastPath: Sendable {
    package nonisolated init() {}

    package nonisolated enum ParseResult: Sendable {
        case parsed(GmailInboxFeed?)
        case fallback
    }

    struct ByteRange {
        let start: Int
        let end: Int
    }

    /// Parses standard UTF-8 Gmail Atom feeds without `XMLParser` / Objective-C bridging.
    /// Returns `.fallback` on comments, CDATA, DOCTYPE, unknown entities, or any XML anomaly so
    /// the caller falls back to `XMLParser` for 100% parity.
    package static func parseAtom(_ data: Data) -> ParseResult {
        data.withUnsafeBytes { raw in
            parseAtomBytes(raw.bindMemory(to: UInt8.self))
        }
    }

    private static func parseAtomBytes(_ buf: UnsafeBufferPointer<UInt8>) -> ParseResult {
        let count = buf.count
        var i = 0
        if count >= 3 && buf[0] == 0xEF && buf[1] == 0xBB && buf[2] == 0xBF { i = 3 }
        while i < count && isASCIIWhitespace(buf[i]) { i += 1 }
        if i + 5 <= count && buf[i] == 0x3C && buf[i + 1] == 0x3F {
            guard let close = findProcessingInstructionEnd(buf, from: i + 2) else { return .fallback }
            i = close + 2
        }

        var tagStack: [ByteRange] = []
        tagStack.reserveCapacity(8)
        var scratch: [UInt8] = []
        scratch.reserveCapacity(256)
        var sawRoot = false
        var isFeed = false
        var feedTitle = ""

        var inEntry = false
        var inAuthor = false
        var entryID: String?
        var entryTitle: String?
        var entrySummary: String?
        var entryIssuedDate: Date?
        var entryModifiedDate: Date?
        var entryEmail: String?

        var entries: [GmailInboxFeed.Entry] = []
        var textStart = i
        var textHasAmp = false
        var textHasNonASCII = false

        while i < count {
            let b = buf[i]
            if b == 0x3C {
                let textEnd = i
                guard i + 1 < count else { return .fallback }
                let next = buf[i + 1]
                if next == 0x21 || next == 0x3F { return .fallback }

                if next == 0x2F {
                    let nameStart = i + 2
                    var nameEnd = nameStart
                    while nameEnd < count && isTagNameByte(buf[nameEnd]) { nameEnd += 1 }
                    guard nameEnd > nameStart else { return .fallback }
                    var closeIdx = nameEnd
                    while closeIdx < count && isASCIIWhitespace(buf[closeIdx]) { closeIdx += 1 }
                    guard closeIdx < count && buf[closeIdx] == 0x3E else { return .fallback }
                    let tagRange = ByteRange(start: nameStart, end: nameEnd)
                    guard let open = tagStack.popLast(), rangesEqual(buf, open, tagRange) else { return .fallback }

                    if rangeEquals(buf, tagRange, "author") {
                        inAuthor = false
                    } else if rangeEquals(buf, tagRange, "entry") {
                        if inEntry,
                           let id = entryID, !id.isEmpty,
                           let sender = entryEmail, sender.utf8.contains(0x40),
                           let issued = entryIssuedDate ?? entryModifiedDate {
                            entries.append(GmailInboxFeed.Entry(
                                id: id, subject: entryTitle ?? "", snippet: entrySummary ?? "",
                                senderAddress: sender, receivedAt: issued
                            ))
                        }
                        inEntry = false
                        entryID = nil; entryTitle = nil; entrySummary = nil
                        entryIssuedDate = nil; entryModifiedDate = nil; entryEmail = nil
                    } else if !inEntry {
                        if feedTitle.isEmpty && rangeEquals(buf, tagRange, "title") {
                            guard let decoded = decodeAndTrim(buf, start: textStart, end: textEnd, hasAmp: textHasAmp, hasNonASCII: textHasNonASCII, scratch: &scratch) else {
                                return .fallback
                            }
                            feedTitle = decoded
                        }
                    } else if inAuthor && rangeEquals(buf, tagRange, "email") {
                        guard let decoded = decodeAndTrim(buf, start: textStart, end: textEnd, hasAmp: textHasAmp, hasNonASCII: textHasNonASCII, scratch: &scratch) else {
                            return .fallback
                        }
                        entryEmail = decoded
                    } else if inAuthor && rangeEquals(buf, tagRange, "name") {
                        // Ignored, matching AtomReader.
                    } else if rangeEquals(buf, tagRange, "title") {
                        guard let decoded = decodeAndTrim(buf, start: textStart, end: textEnd, hasAmp: textHasAmp, hasNonASCII: textHasNonASCII, scratch: &scratch) else { return .fallback }
                        entryTitle = decoded
                    } else if rangeEquals(buf, tagRange, "summary") {
                        guard let decoded = decodeAndTrim(buf, start: textStart, end: textEnd, hasAmp: textHasAmp, hasNonASCII: textHasNonASCII, scratch: &scratch) else { return .fallback }
                        entrySummary = decoded
                    } else if rangeEquals(buf, tagRange, "issued") {
                        guard let parsed = parseDateRange(buf, start: textStart, end: textEnd, hasAmp: textHasAmp, hasNonASCII: textHasNonASCII, scratch: &scratch) else { return .fallback }
                        entryIssuedDate = parsed
                    } else if rangeEquals(buf, tagRange, "modified") {
                        guard let parsed = parseDateRange(buf, start: textStart, end: textEnd, hasAmp: textHasAmp, hasNonASCII: textHasNonASCII, scratch: &scratch) else { return .fallback }
                        entryModifiedDate = parsed
                    } else if rangeEquals(buf, tagRange, "id") {
                        guard let decoded = decodeAndTrim(buf, start: textStart, end: textEnd, hasAmp: textHasAmp, hasNonASCII: textHasNonASCII, scratch: &scratch) else { return .fallback }
                        entryID = decoded
                    }

                    i = closeIdx + 1
                    textStart = i; textHasAmp = false; textHasNonASCII = false
                    continue
                } else {
                    if sawRoot && tagStack.isEmpty { return .fallback }
                    let nameStart = i + 1
                    var nameEnd = nameStart
                    while nameEnd < count && isTagNameByte(buf[nameEnd]) { nameEnd += 1 }
                    guard nameEnd > nameStart else { return .fallback }
                    guard let tagEnd = scanTagEnd(buf, from: nameEnd) else { return .fallback }
                    let selfClosing = buf[tagEnd - 1] == 0x2F
                    let tagRange = ByteRange(start: nameStart, end: nameEnd)

                    sawRoot = true
                    if rangeEquals(buf, tagRange, "feed") {
                        isFeed = true
                    } else if rangeEquals(buf, tagRange, "entry"), !selfClosing {
                        inEntry = true
                        entryID = nil; entryTitle = nil; entrySummary = nil
                        entryIssuedDate = nil; entryModifiedDate = nil; entryEmail = nil
                    } else if rangeEquals(buf, tagRange, "author"), !selfClosing {
                        inAuthor = true
                    }

                    if !selfClosing { tagStack.append(tagRange) }
                    i = tagEnd + 1
                    textStart = i; textHasAmp = false; textHasNonASCII = false
                    continue
                }
            } else {
                if b < 0x20 && !isASCIIWhitespace(b) { return .fallback }
                if tagStack.isEmpty && !isASCIIWhitespace(b) { return .fallback }
                if b == 0x26 { textHasAmp = true }
                if b >= 0x80 { textHasNonASCII = true }
                i += 1
            }
        }

        guard sawRoot && tagStack.isEmpty else { return .fallback }
        guard isFeed, let account = address(in: feedTitle) else { return .parsed(nil) }
        return .parsed(GmailInboxFeed(account: account, entries: entries))
    }

    /// Parses an `<issued>` / `<modified>` byte range directly via `BrowserCivilTime.parseISO8601`
    /// without allocating a `String`. Returns `.some(dateOrNil)` when handled or `nil` on XML entity error.
    private static func parseDateRange(
        _ buf: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int,
        hasAmp: Bool,
        hasNonASCII: Bool,
        scratch: inout [UInt8]
    ) -> Date?? {
        if !hasAmp && !hasNonASCII {
            let slice = UnsafeBufferPointer(rebasing: buf[start..<end])
            if let date = BrowserCivilTime.parseISO8601(slice) {
                return .some(date)
            }
        }
        guard let decoded = decodeAndTrim(buf, start: start, end: end, hasAmp: hasAmp, hasNonASCII: hasNonASCII, scratch: &scratch) else {
            return nil
        }
        return .some(GmailInboxFeed.parseDate(decoded))
    }

    private static func findProcessingInstructionEnd(_ buf: UnsafeBufferPointer<UInt8>, from start: Int) -> Int? {
        var i = start
        while i + 1 < buf.count {
            if buf[i] == 0x3F && buf[i + 1] == 0x3E { return i }
            i += 1
        }
        return nil
    }

    private static func scanTagEnd(_ buf: UnsafeBufferPointer<UInt8>, from start: Int) -> Int? {
        let count = buf.count
        var i = start
        while i < count {
            let b = buf[i]
            if b == 0x3E { return i }
            if b == 0x3C { return nil }
            if b == 0x22 || b == 0x27 {
                let quote = b
                i += 1
                while i < count && buf[i] != quote {
                    if buf[i] == 0x3C { return nil }
                    i += 1
                }
                guard i < count else { return nil }
            }
            i += 1
        }
        return nil
    }

    @inline(__always)
    static func isASCIILetter(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
    }

    @inline(__always)
    static func isASCIIDigit(_ b: UInt8) -> Bool {
        b >= 0x30 && b <= 0x39
    }

    @inline(__always)
    static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D
    }

    @inline(__always)
    static func isTagNameByte(_ b: UInt8) -> Bool {
        isASCIILetter(b) || isASCIIDigit(b) || b == 0x2D || b == 0x5F || b == 0x3A || b == 0x2E
    }

    @inline(__always)
    static func rangesEqual(_ buf: UnsafeBufferPointer<UInt8>, _ a: ByteRange, _ b: ByteRange) -> Bool {
        let len = a.end - a.start
        guard len == b.end - b.start else { return false }
        for k in 0..<len where buf[a.start + k] != buf[b.start + k] { return false }
        return true
    }

    @inline(__always)
    static func rangeEquals(_ buf: UnsafeBufferPointer<UInt8>, _ r: ByteRange, _ literal: StaticString) -> Bool {
        let len = literal.utf8CodeUnitCount
        guard r.end - r.start == len else { return false }
        let lit = literal.utf8Start
        for k in 0..<len where buf[r.start + k] != lit[k] { return false }
        return true
    }
}
