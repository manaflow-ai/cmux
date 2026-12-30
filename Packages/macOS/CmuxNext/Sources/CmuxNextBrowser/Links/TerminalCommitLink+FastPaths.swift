import Foundation

nonisolated extension TerminalCommitLink {
    static func fastASCIIWebBase(remote: String) -> URL?? {
        remote.utf8.withContiguousStorageIfAvailable { buf -> URL?? in
            let n = buf.count
            var lo = 0
            while lo < n {
                let b = buf[lo]
                if b >= 0x80 { return nil }
                if !BrowserUTF8FastPaths.isHorizontalWS(b) { break }
                lo += 1
            }
            var hi = n
            while hi > lo {
                let b = buf[hi - 1]
                if b >= 0x80 { return nil }
                if !BrowserUTF8FastPaths.isHorizontalWS(b) { break }
                hi -= 1
            }
            guard lo < hi else { return .some(nil) }
            for i in lo..<hi where buf[i] >= 0x80 { return nil }

            let sep = BrowserUTF8FastPaths.indexOfSchemeSeparator(buf, start: lo, end: hi)
            var isHTTP = false
            var hostStart: Int, hostEnd: Int, pathStart: Int, pathEnd = hi
            var portStart = -1, portEnd = -1

            if sep >= 0 {
                let isHTTPS = BrowserUTF8FastPaths.equalsLowerASCII(buf, start: lo, end: sep, "https")
                let isPlainHTTP = !isHTTPS && BrowserUTF8FastPaths.equalsLowerASCII(buf, start: lo, end: sep, "http")
                let isOther = !isHTTPS && !isPlainHTTP && (
                    BrowserUTF8FastPaths.equalsLowerASCII(buf, start: lo, end: sep, "ssh")
                        || BrowserUTF8FastPaths.equalsLowerASCII(buf, start: lo, end: sep, "git")
                        || BrowserUTF8FastPaths.equalsLowerASCII(buf, start: lo, end: sep, "git+ssh")
                        || BrowserUTF8FastPaths.equalsLowerASCII(buf, start: lo, end: sep, "ssh+git")
                )
                guard isHTTPS || isPlainHTTP || isOther else { return .some(nil) }
                isHTTP = isPlainHTTP
                let afterScheme = sep + 3
                var slash = -1
                for i in afterScheme..<hi where buf[i] == 0x2F { slash = i; break }
                guard slash >= 0 else { return .some(nil) }
                hostStart = afterScheme
                hostEnd = slash
                pathStart = slash + 1
                for i in stride(from: hostEnd - 1, through: hostStart, by: -1) where buf[i] == 0x40 {
                    hostStart = i + 1; break
                }
                for i in stride(from: hostEnd - 1, through: hostStart, by: -1) where buf[i] == 0x3A {
                    if isHTTPS || isPlainHTTP {
                        let pStart = i + 1, pLen = hostEnd - pStart
                        guard pLen >= 1 && pLen <= 5 else { return .some(nil) }
                        for k in pStart..<hostEnd where !BrowserUTF8FastPaths.isDigit(buf[k]) { return .some(nil) }
                        portStart = i
                        portEnd = hostEnd
                    }
                    hostEnd = i
                    break
                }
            } else {
                var colon = -1
                for i in lo..<hi {
                    let b = buf[i]
                    if b == 0x2F { return .some(nil) }
                    if b == 0x3A { colon = i; break }
                }
                guard colon >= 0 else { return .some(nil) }
                hostStart = lo
                hostEnd = colon
                pathStart = colon + 1
                for i in stride(from: hostEnd - 1, through: hostStart, by: -1) where buf[i] == 0x40 {
                    hostStart = i + 1; break
                }
            }

            if pathEnd > pathStart && buf[pathEnd - 1] == 0x2F { pathEnd -= 1 }
            if pathEnd - pathStart >= 4
                && buf[pathEnd - 4] == 0x2E && buf[pathEnd - 3] == 0x67
                && buf[pathEnd - 2] == 0x69 && buf[pathEnd - 1] == 0x74 {
                pathEnd -= 4
            }

            guard hostEnd > hostStart else { return .some(nil) }
            @inline(__always)
            func isAllowed(_ b: UInt8) -> Bool {
                BrowserUTF8FastPaths.isAlnum(b) || b == 0x2D || b == 0x2E || b == 0x5F || b == 0x7E || b == 0x2F
            }
            var hasDot = false
            for i in hostStart..<hostEnd {
                let b = buf[i]
                guard isAllowed(b) else { return .some(nil) }
                if b == 0x2E { hasDot = true }
            }
            guard hasDot else { return .some(nil) }

            var partCount = 0, joinedPathBytes = 0, inPart = false
            for i in pathStart..<pathEnd {
                let b = buf[i]
                guard isAllowed(b) else { return .some(nil) }
                if b == 0x2F {
                    inPart = false
                } else {
                    if !inPart {
                        if partCount > 0 { joinedPathBytes += 1 }
                        partCount += 1
                        inPart = true
                    }
                    joinedPathBytes += 1
                }
            }
            guard partCount >= 2 else { return .some(nil) }

            let schemeLen = isHTTP ? 7 : 8
            let hostLen = hostEnd - hostStart
            let portLen = portStart >= 0 ? (portEnd - portStart) : 0
            let total = schemeLen + hostLen + portLen + 1 + joinedPathBytes
            let urlString = String(unsafeUninitializedCapacity: total) { out in
                var dst = 0
                out[0] = 0x68; out[1] = 0x74; out[2] = 0x74; out[3] = 0x70
                if isHTTP {
                    out[4] = 0x3A; out[5] = 0x2F; out[6] = 0x2F; dst = 7
                } else {
                    out[4] = 0x73; out[5] = 0x3A; out[6] = 0x2F; out[7] = 0x2F; dst = 8
                }
                for i in hostStart..<hostEnd { out[dst] = BrowserUTF8FastPaths.lower(buf[i]); dst += 1 }
                if portStart >= 0 {
                    for i in portStart..<portEnd { out[dst] = buf[i]; dst += 1 }
                }
                out[dst] = 0x2F; dst += 1
                var started = false, emittedPart = false
                for i in pathStart..<pathEnd {
                    let b = buf[i]
                    if b == 0x2F {
                        started = false
                    } else {
                        if !started {
                            if emittedPart { out[dst] = 0x2F; dst += 1 }
                            started = true
                            emittedPart = true
                        }
                        out[dst] = b; dst += 1
                    }
                }
                return dst
            }
            return .some(URL(string: urlString))
        } ?? nil
    }

}
