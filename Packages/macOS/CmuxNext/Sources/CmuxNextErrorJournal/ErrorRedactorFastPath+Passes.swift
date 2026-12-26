import Foundation

extension ErrorRedactorFastPath {
    // MARK: - Pass 1: URL Credentials

    static func passURLCredentials(in src: [UInt8], into dst: inout [UInt8]) -> Bool {
        let count = src.count
        dst.removeAll(keepingCapacity: true)
        var changed = false
        var copiedUpTo = 0
        var searchFloor = 0
        var i = 0

        while i + 2 < count {
            if src[i] == 0x3A, src[i + 1] == 0x2F, src[i + 2] == 0x2F {
                var schemeFloor = i
                while schemeFloor > searchFloor, isSchemeBody(src[schemeFloor - 1]) { schemeFloor -= 1 }
                var schemeStart = schemeFloor
                while schemeStart < i, !isASCIIAlpha(src[schemeStart]) { schemeStart += 1 }
                if schemeStart < i {
                    let afterScheme = i + 3
                    var k = afterScheme
                    var lastAt = -1
                    while k < count, !isURLCredStop(src[k]) {
                        if src[k] == 0x40 { lastAt = k }
                        k += 1
                    }
                    if lastAt > afterScheme {
                        if !changed { dst.reserveCapacity(count); changed = true }
                        if afterScheme > copiedUpTo { dst.append(contentsOf: src[copiedUpTo..<afterScheme]) }
                        dst.append(contentsOf: redactedBytes)
                        dst.append(0x40)
                        copiedUpTo = lastAt + 1
                        searchFloor = lastAt + 1
                        i = lastAt + 1
                        continue
                    }
                }
                i += 3
                continue
            }
            i += 1
        }
        if changed {
            if copiedUpTo < count { dst.append(contentsOf: src[copiedUpTo..<count]) }
            return true
        }
        return false
    }

    // MARK: - Pass 2: Auth & Cookie Headers

    static func passAuthCookieHeaders(in src: [UInt8], into dst: inout [UInt8]) -> Bool {
        let count = src.count
        dst.removeAll(keepingCapacity: true)
        var changed = false
        var copiedUpTo = 0
        var i = 0

        while i < count {
            let lower = src[i] | 0x20
            if (lower == 0x61 || lower == 0x63 || lower == 0x70 || lower == 0x73),
               (i == 0 || !ErrorRedactorAssignmentsFastPath.isASCIIWord(src[i - 1])) {
                let nameLen = matchAuthOrCookieHeader(src, at: i)
                if nameLen > 0 {
                    var p = i + nameLen
                    while p < count, ErrorRedactorAssignmentsFastPath.isASCIISpace(src[p]) { p += 1 }
                    if p < count, (src[p] == 0x3A || src[p] == 0x3D) {
                        p += 1
                        let afterSep = p
                        while p < count, ErrorRedactorAssignmentsFastPath.isASCIISpace(src[p]) { p += 1 }
                        let wsEnd = p
                        var valStart = -1
                        var valEnd = -1
                        if wsEnd < count, src[wsEnd] != 0x0A, src[wsEnd] != 0x0D {
                            valStart = wsEnd
                            var e = wsEnd + 1
                            while e < count, src[e] != 0x0A, src[e] != 0x0D { e += 1 }
                            valEnd = e
                        } else {
                            var bt = wsEnd - 1
                            while bt >= afterSep {
                                if src[bt] != 0x0A && src[bt] != 0x0D {
                                    valStart = bt
                                    valEnd = bt + 1
                                    break
                                }
                                bt -= 1
                            }
                        }
                        if valStart >= 0 {
                            if !changed { dst.reserveCapacity(count); changed = true }
                            if valStart > copiedUpTo { dst.append(contentsOf: src[copiedUpTo..<valStart]) }
                            dst.append(contentsOf: redactedBytes)
                            copiedUpTo = valEnd
                            i = valEnd
                            continue
                        }
                    }
                }
            }
            i += 1
        }
        if changed {
            if copiedUpTo < count { dst.append(contentsOf: src[copiedUpTo..<count]) }
            return true
        }
        return false
    }

    private static func matchAuthOrCookieHeader(_ src: [UInt8], at i: Int) -> Int {
        let rem = src.count - i
        switch src[i] | 0x20 {
        case 0x70: return rem >= 19 && equalsLower(src, i, "proxy-authorization") ? 19 : 0
        case 0x61: return rem >= 13 && equalsLower(src, i, "authorization") ? 13 : 0
        case 0x73: return rem >= 10 && equalsLower(src, i, "set-cookie") ? 10 : 0
        case 0x63: return rem >= 6 && equalsLower(src, i, "cookie") ? 6 : 0
        default: return 0
        }
    }

    // MARK: - Pass 3: Bearer Tokens

    static func passBearer(in src: [UInt8], into dst: inout [UInt8]) -> Bool {
        let count = src.count
        dst.removeAll(keepingCapacity: true)
        var changed = false
        var copiedUpTo = 0
        var i = 0

        while i + 7 < count {
            if (src[i] == 0x62 || src[i] == 0x42),
               (i == 0 || !ErrorRedactorAssignmentsFastPath.isASCIIWord(src[i - 1])),
               equalsLower(src, i, "bearer") {
                var p = i + 6
                let wsStart = p
                while p < count, ErrorRedactorAssignmentsFastPath.isASCIISpace(src[p]) { p += 1 }
                if p > wsStart {
                    let tokStart = p
                    while p < count, isBearerTokenChar(src[p]) { p += 1 }
                    if p > tokStart {
                        if !changed { dst.reserveCapacity(count); changed = true }
                        if i > copiedUpTo { dst.append(contentsOf: src[copiedUpTo..<i]) }
                        dst.append(contentsOf: bearerRedactedBytes)
                        copiedUpTo = p
                        i = p
                        continue
                    }
                }
            }
            i += 1
        }
        if changed {
            if copiedUpTo < count { dst.append(contentsOf: src[copiedUpTo..<count]) }
            return true
        }
        return false
    }

    // MARK: - Pass 4: JWTs

    static func passJWT(in src: [UInt8], into dst: inout [UInt8]) -> Bool {
        let count = src.count
        dst.removeAll(keepingCapacity: true)
        var changed = false
        var copiedUpTo = 0
        var i = 0

        while i + 23 <= count {
            if src[i] == 0x65, src[i + 1] == 0x79, src[i + 2] == 0x4A,
               (i == 0 || !ErrorRedactorAssignmentsFastPath.isASCIIWord(src[i - 1])) {
                var p = i + 3
                let s1 = p
                while p < count, isTokenBodyChar(src[p]) { p += 1 }
                if p - s1 >= 6, p < count, src[p] == 0x2E {
                    p += 1
                    let s2 = p
                    while p < count, isTokenBodyChar(src[p]) { p += 1 }
                    if p - s2 >= 6, p < count, src[p] == 0x2E {
                        p += 1
                        let s3 = p
                        while p < count, isTokenBodyChar(src[p]) { p += 1 }
                        if p - s3 >= 6 {
                            if !changed { dst.reserveCapacity(count); changed = true }
                            if i > copiedUpTo { dst.append(contentsOf: src[copiedUpTo..<i]) }
                            dst.append(contentsOf: jwtBytes)
                            copiedUpTo = p
                            i = p
                            continue
                        }
                    }
                }
            }
            i += 1
        }
        if changed {
            if copiedUpTo < count { dst.append(contentsOf: src[copiedUpTo..<count]) }
            return true
        }
        return false
    }

    // MARK: - Pass 5: Prefixed API Keys

    static func passAPIKeys(in src: [UInt8], into dst: inout [UInt8]) -> Bool {
        let count = src.count
        dst.removeAll(keepingCapacity: true)
        var changed = false
        var copiedUpTo = 0
        var i = 0

        while i + 14 <= count {
            if i == 0 || !ErrorRedactorAssignmentsFastPath.isASCIIWord(src[i - 1]) {
                let prefixLen = matchAPIKeyPrefix(src, at: i)
                if prefixLen > 0 {
                    var p = i + prefixLen
                    let bodyStart = p
                    while p < count, isTokenBodyChar(src[p]) { p += 1 }
                    if p - bodyStart >= 12 {
                        if !changed { dst.reserveCapacity(count); changed = true }
                        if i > copiedUpTo { dst.append(contentsOf: src[copiedUpTo..<i]) }
                        dst.append(contentsOf: redactedBytes)
                        copiedUpTo = p
                        i = p
                        continue
                    }
                }
            }
            i += 1
        }
        if changed {
            if copiedUpTo < count { dst.append(contentsOf: src[copiedUpTo..<count]) }
            return true
        }
        return false
    }

    private static func matchAPIKeyPrefix(_ src: [UInt8], at i: Int) -> Int {
        let rem = src.count - i
        switch src[i] {
        case 0x73, 0x70, 0x72: return rem >= 2 && src[i + 1] == 0x6B ? 2 : 0
        case 0x67:
            if rem >= 3, src[i + 1] == 0x68 {
                let b2 = src[i + 2]
                if b2 == 0x70 || b2 == 0x6F || b2 == 0x75 || b2 == 0x73 || b2 == 0x72 { return 3 }
            }
            return rem >= 10 && equalsExact(src, i, "github_pat") ? 10 : 0
        case 0x78:
            if rem >= 4, src[i + 1] == 0x6F, src[i + 2] == 0x78 {
                let b3 = src[i + 3]
                if b3 == 0x61 || b3 == 0x62 || b3 == 0x70 || b3 == 0x72 || b3 == 0x73 { return 4 }
            }
            return 0
        case 0x41:
            return rem >= 4 && (src[i + 1] == 0x4B || src[i + 1] == 0x53)
                && src[i + 2] == 0x49 && src[i + 3] == 0x41 ? 4 : 0
        default: return 0
        }
    }

    // MARK: - Pass 6: Long Opaque Blobs

    static func passLongBlobs(in src: [UInt8], into dst: inout [UInt8]) -> Bool {
        let count = src.count
        dst.removeAll(keepingCapacity: true)
        var changed = false
        var copiedUpTo = 0
        var i = 0

        while i < count {
            if isBlobChar(src[i]) {
                let start = i
                i += 1
                while i < count, isBlobChar(src[i]) { i += 1 }
                if i - start >= 48 {
                    if !changed { dst.reserveCapacity(count); changed = true }
                    if start > copiedUpTo { dst.append(contentsOf: src[copiedUpTo..<start]) }
                    dst.append(contentsOf: blobBytes)
                    copiedUpTo = i
                }
                continue
            }
            i += 1
        }
        if changed {
            if copiedUpTo < count { dst.append(contentsOf: src[copiedUpTo..<count]) }
            return true
        }
        return false
    }
}
