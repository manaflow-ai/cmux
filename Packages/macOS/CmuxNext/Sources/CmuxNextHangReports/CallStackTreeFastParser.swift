import Foundation

/// Zero-DOM streaming UTF-8 JSON parser for `MXCallStackTree.jsonRepresentation()`.
///
/// Parses frames into a flat value-type arena storing raw UTF-8 byte slices (zero `NSDictionary`,
/// `NSArray`, `NSNumber`, or discarded `String` allocations), skips unrelated keys in-place,
/// tracks only the single heaviest caller per frame, and decodes `String`s only for the winning
/// `<= limit` frames.
nonisolated enum CallStackTreeFastParser {
    static let maxDepth = 512

    static func stack(_ json: Data, limit: Int) -> [CallStackTreeReader.RawFrame] {
        guard !json.isEmpty else { return [] }
        return json.withUnsafeBytes { raw -> [CallStackTreeReader.RawFrame] in
            let buf = raw.bindMemory(to: UInt8.self)
            guard let base = buf.baseAddress else { return [] }
            var parser = Parser(base: base, count: buf.count)
            return parser.parse(limit: limit)
        }
    }

    struct SliceRef {
        var start: Int
        var end: Int
        var hasEscape: Bool
    }

    struct FrameNode {
        var binaryName: SliceRef?
        var binaryUUID: SliceRef?
        var offset: UInt64?
        var sampleCount: UInt64 = 0
        var heaviestSubFrame: Int = -1
    }

    struct Parser {
        let base: UnsafePointer<UInt8>
        let count: Int
        var pos: Int = 0
        var depth: Int = 0
        var arena: [FrameNode] = []
        var scratch: [UInt8] = []

        init(base: UnsafePointer<UInt8>, count: Int) {
            self.base = base
            self.count = count
        }

        mutating func parse(limit: Int) -> [CallStackTreeReader.RawFrame] {
            skipWhitespace()
            guard pos < count, base[pos] == 0x7B else { return [] }
            var validCallStacks = false
            var attributedFound = false
            var attributedBestRoot = -1
            var allBestRoot = -1
            var allBestSamples: UInt64 = 0

            guard parseRootObject(
                validCallStacks: &validCallStacks,
                attributedFound: &attributedFound,
                attributedBestRoot: &attributedBestRoot,
                allBestRoot: &allBestRoot,
                allBestSamples: &allBestSamples
            ) else { return [] }

            skipWhitespace()
            guard pos == count, validCallStacks else { return [] }
            var current = attributedFound ? attributedBestRoot : allBestRoot
            guard current >= 0, limit > 0 else { return [] }

            var frames: [CallStackTreeReader.RawFrame] = []
            frames.reserveCapacity(min(limit, 64))
            while current >= 0 && frames.count < limit {
                let node = arena[current]
                frames.append(CallStackTreeReader.RawFrame(
                    binaryName: node.binaryName.map { decodeSlice($0) },
                    binaryUUID: node.binaryUUID.map { decodeSlice($0) },
                    offset: node.offset
                ))
                current = node.heaviestSubFrame
            }
            return frames
        }

        private mutating func parseRootObject(
            validCallStacks: inout Bool,
            attributedFound: inout Bool,
            attributedBestRoot: inout Int,
            allBestRoot: inout Int,
            allBestSamples: inout UInt64
        ) -> Bool {
            depth &+= 1
            guard depth <= CallStackTreeFastParser.maxDepth else { return false }
            defer { depth &-= 1 }
            pos &+= 1
            skipWhitespace()
            guard pos < count else { return false }
            if base[pos] == 0x7D { pos &+= 1; return true }
            var sawCallStacks = false
            while pos < count {
                guard base[pos] == 0x22, let key = scanStringSlice() else { return false }
                skipWhitespace()
                guard pos < count, base[pos] == 0x3A else { return false }
                pos &+= 1
                skipWhitespace()
                if !sawCallStacks && sliceEquals(key, "callStacks") {
                    sawCallStacks = true
                    guard parseCallStacksValue(
                        validCallStacks: &validCallStacks,
                        attributedFound: &attributedFound,
                        attributedBestRoot: &attributedBestRoot,
                        allBestRoot: &allBestRoot,
                        allBestSamples: &allBestSamples
                    ) else { return false }
                } else {
                    guard skipValue() else { return false }
                }
                skipWhitespace()
                guard pos < count else { return false }
                let sep = base[pos]
                if sep == 0x2C { pos &+= 1; skipWhitespace(); continue }
                if sep == 0x7D { pos &+= 1; return true }
                return false
            }
            return false
        }

        private mutating func parseCallStacksValue(
            validCallStacks: inout Bool,
            attributedFound: inout Bool,
            attributedBestRoot: inout Int,
            allBestRoot: inout Int,
            allBestSamples: inout UInt64
        ) -> Bool {
            guard pos < count else { return false }
            guard base[pos] == 0x5B else { return skipValue() }
            depth &+= 1
            guard depth <= CallStackTreeFastParser.maxDepth else { return false }
            defer { depth &-= 1 }
            pos &+= 1
            skipWhitespace()
            guard pos < count else { return false }
            if base[pos] == 0x5D { pos &+= 1; return true }

            var allElementsObjects = true
            var elementCount = 0
            while pos < count {
                elementCount &+= 1
                if base[pos] != 0x7B {
                    allElementsObjects = false
                    guard skipValue() else { return false }
                } else if attributedFound || !allElementsObjects {
                    guard skipValue() else { return false }
                } else {
                    var isAttributed = false
                    var bestRoot = -1
                    var bestSamples: UInt64 = 0
                    guard parseStackObject(isAttributed: &isAttributed, bestRoot: &bestRoot, bestSamples: &bestSamples) else {
                        return false
                    }
                    if isAttributed {
                        attributedFound = true
                        attributedBestRoot = bestRoot
                    } else if bestRoot >= 0 && (allBestRoot < 0 || bestSamples > allBestSamples) {
                        allBestRoot = bestRoot
                        allBestSamples = bestSamples
                    }
                }
                skipWhitespace()
                guard pos < count else { return false }
                let sep = base[pos]
                if sep == 0x2C { pos &+= 1; skipWhitespace(); continue }
                if sep == 0x5D { pos &+= 1; validCallStacks = allElementsObjects && elementCount > 0; return true }
                return false
            }
            return false
        }

        private mutating func parseStackObject(isAttributed: inout Bool, bestRoot: inout Int, bestSamples: inout UInt64) -> Bool {
            depth &+= 1
            guard depth <= CallStackTreeFastParser.maxDepth else { return false }
            defer { depth &-= 1 }
            pos &+= 1
            skipWhitespace()
            guard pos < count else { return false }
            if base[pos] == 0x7D { pos &+= 1; return true }
            var sawAttributed = false, sawRoots = false
            while pos < count {
                guard base[pos] == 0x22, let key = scanStringSlice() else { return false }
                skipWhitespace()
                guard pos < count, base[pos] == 0x3A else { return false }
                pos &+= 1
                skipWhitespace()
                if !sawAttributed && sliceEquals(key, "threadAttributed") {
                    sawAttributed = true
                    guard parseAttributedFlag(&isAttributed) else { return false }
                } else if !sawRoots && sliceEquals(key, "callStackRootFrames") {
                    sawRoots = true
                    guard parseFrameArray(bestIndex: &bestRoot, bestSamples: &bestSamples) else { return false }
                } else {
                    guard skipValue() else { return false }
                }
                skipWhitespace()
                guard pos < count else { return false }
                let sep = base[pos]
                if sep == 0x2C { pos &+= 1; skipWhitespace(); continue }
                if sep == 0x7D { pos &+= 1; return true }
                return false
            }
            return false
        }

        private mutating func parseAttributedFlag(_ isAttributed: inout Bool) -> Bool {
            guard pos < count else { return false }
            if base[pos] == 0x74 {
                guard pos &+ 4 <= count, base[pos &+ 1] == 0x72, base[pos &+ 2] == 0x75, base[pos &+ 3] == 0x65 else { return false }
                pos &+= 4; isAttributed = true; return true
            }
            if base[pos] == 0x2D || (base[pos] >= 0x30 && base[pos] <= 0x39) {
                var numVal: Double?
                guard parseNumberValue(doubleOut: &numVal, uintOut: nil) else { return false }
                if let d = numVal, d == 1.0 { isAttributed = true }
                return true
            }
            return skipValue()
        }

        private mutating func parseFrameArray(bestIndex: inout Int, bestSamples: inout UInt64) -> Bool {
            guard pos < count else { return false }
            guard base[pos] == 0x5B else { return skipValue() }
            depth &+= 1
            guard depth <= CallStackTreeFastParser.maxDepth else { return false }
            defer { depth &-= 1 }
            pos &+= 1
            skipWhitespace()
            guard pos < count else { return false }
            if base[pos] == 0x5D { pos &+= 1; return true }
            var allObjects = true, localBest = -1
            var localSamples: UInt64 = 0
            while pos < count {
                if base[pos] != 0x7B {
                    allObjects = false
                    guard skipValue() else { return false }
                } else if !allObjects {
                    guard skipValue() else { return false }
                } else {
                    guard let idx = parseFrameObject() else { return false }
                    let sc = arena[idx].sampleCount
                    if localBest < 0 || sc > localSamples { localBest = idx; localSamples = sc }
                }
                skipWhitespace()
                guard pos < count else { return false }
                let sep = base[pos]
                if sep == 0x2C { pos &+= 1; skipWhitespace(); continue }
                if sep == 0x5D { pos &+= 1; if allObjects { bestIndex = localBest; bestSamples = localSamples }; return true }
                return false
            }
            return false
        }

        private mutating func parseFrameObject() -> Int? {
            depth &+= 1
            guard depth <= CallStackTreeFastParser.maxDepth else { return nil }
            defer { depth &-= 1 }
            pos &+= 1
            skipWhitespace()
            guard pos < count else { return nil }
            var node = FrameNode()
            if base[pos] == 0x7D { pos &+= 1; let idx = arena.count; arena.append(node); return idx }
            var sawName = false, sawUUID = false, sawOffset = false, sawSamples = false, sawSub = false
            while pos < count {
                guard base[pos] == 0x22, let key = scanStringSlice() else { return nil }
                skipWhitespace()
                guard pos < count, base[pos] == 0x3A else { return nil }
                pos &+= 1
                skipWhitespace()
                guard pos < count else { return nil }
                if !sawName && sliceEquals(key, "binaryName") {
                    sawName = true
                    if base[pos] == 0x22 { guard let v = scanStringSlice() else { return nil }; node.binaryName = v }
                    else { guard skipValue() else { return nil } }
                } else if !sawUUID && sliceEquals(key, "binaryUUID") {
                    sawUUID = true
                    if base[pos] == 0x22 { guard let v = scanStringSlice() else { return nil }; node.binaryUUID = v }
                    else { guard skipValue() else { return nil } }
                } else if !sawOffset && sliceEquals(key, "offsetIntoBinaryTextSegment") {
                    sawOffset = true
                    var u: UInt64?
                    guard parseUnsignedField(&u) else { return nil }
                    node.offset = u
                } else if !sawSamples && sliceEquals(key, "sampleCount") {
                    sawSamples = true
                    var u: UInt64?
                    guard parseUnsignedField(&u) else { return nil }
                    node.sampleCount = u ?? 0
                } else if !sawSub && sliceEquals(key, "subFrames") {
                    sawSub = true
                    var bestSub = -1
                    var bestSubSamples: UInt64 = 0
                    guard parseFrameArray(bestIndex: &bestSub, bestSamples: &bestSubSamples) else { return nil }
                    node.heaviestSubFrame = bestSub
                } else {
                    guard skipValue() else { return nil }
                }
                skipWhitespace()
                guard pos < count else { return nil }
                let sep = base[pos]
                if sep == 0x2C { pos &+= 1; skipWhitespace(); continue }
                if sep == 0x7D { pos &+= 1; let idx = arena.count; arena.append(node); return idx }
                return nil
            }
            return nil
        }
    }
}
