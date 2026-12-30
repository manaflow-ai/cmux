import CoreFoundation
import Foundation

/// The main run loop's display, layout and commit observers, checked against ``CommitBoundary``.
///
/// ``CommitBoundary`` is right only while every observer that lays out, displays or commits the
/// turn runs at an order below ``CommitBoundary/order``. The audit judges observers by position, not
/// by name: a block observer (`CFRunLoopObserverCreateWithHandler`, SwiftUI's update cycle, an AppKit
/// observer on a later major) prints as a trampoline (`__CFRunLoopObserverCreateWithHandler_block_invoke`,
/// `???`), so every observer after the boundary at before-waiting or exit is late, except the
/// boundary's own order and the autorelease pool pop at INT_MAX: Core Animation's transaction observer and
/// AppKit's own (its display cycle, constraint and layout passes). Which observers exist, and
/// their orders, belong to the macOS major, so this reads them from the running process
/// (`CFCopyDescription` of the run loop) instead of assuming: `SignpostsTests` checks a bare test process,
/// an App test checks one with `NSApplication` and a window, and the App's `debug.commit_boundary`
/// socket command reports the running app on any fleet host (macOS 14, 15, 26, 27).
///
/// ```swift
/// let audit = CommitBoundaryAudit.mainRunLoop()
/// precondition(audit.late.isEmpty, "\(audit.late)")
/// ```
public nonisolated struct CommitBoundaryAudit: Sendable, Hashable {
    /// Every observer of the dump, each once (a dump lists an observer once per mode), by order.
    public var observers: [CommitBoundaryObserver]

    /// Reads `description`, a `CFCopyDescription` dump of a run loop.
    ///
    /// - Parameter description: The dump (`order = 2000000, callout = _ZN2CA11Transaction...`).
    public init(description: String) {
        observers = Self.observers(in: description).sorted()
    }

    /// The main run loop's audit now.
    @MainActor
    public static func mainRunLoop() -> CommitBoundaryAudit {
        CommitBoundaryAudit(description: CFCopyDescription(CFRunLoopGetMain()) as String)
    }

    /// Core Animation's commit observers among ``observers``.
    public var coreAnimation: [CommitBoundaryObserver] { observers.filter(\.isCoreAnimation) }

    /// The observers that run after ``CommitBoundary`` in the same pass, whatever their callout is
    /// called: each one makes `action.commit` end before its work. Not late: an observer at the
    /// boundary's own order (the boundary, or a tie whose order CFRunLoop leaves to insertion), the
    /// reviewed system observers that draw and commit nothing (``CommitBoundaryObserver/isReviewedAfterBoundary``),
    /// and cmux's own observers whose context says they draw nothing
    /// (``CommitBoundaryObserver/drawsNothingAfterCommit``). Empty when the boundary is right on this macOS.
    public var late: [CommitBoundaryObserver] {
        observers.filter {
            $0.order > CommitBoundary.order && $0.firesAtTheBoundary && !$0.isReviewedAfterBoundary
                && !$0.drawsNothingAfterCommit
        }
    }

    private static let observerRegex = try? NSRegularExpression(
        pattern: #"(?:activities = (0x[0-9a-fA-F]+),[^{}]*?)?order = (-?\d+), callout = ([^\s(]+)"#
    )
    private static let trimChars = CharacterSet(charactersIn: "\",) \t")

    private static func observers(in description: String) -> Set<CommitBoundaryObserver> {
        var copy = description
        return copy.withUTF8 { parseObserversUTF8($0) }
    }

    private static func parseObserversUTF8(_ buf: UnsafeBufferPointer<UInt8>) -> Set<CommitBoundaryObserver> {
        let n = buf.count
        guard n >= 18 else { return [] }
        var found: Set<CommitBoundaryObserver> = []
        var searchPos = 0
        while let marker = findLiteral(in: buf, from: searchPos, limit: n, "<CFRunLoopObserver") {
            let bodyStart = marker &+ 18
            let nextMarker = findLiteral(in: buf, from: bodyStart, limit: n, "<CFRunLoopObserver") ?? n
            // One entry per observer: from its `<CFRunLoopObserver` to the next one or the end of its line.
            var lineStart = bodyStart
            while lineStart < nextMarker && buf[lineStart] == 0x0A { lineStart &+= 1 }
            let lineEnd: Int
            if lineStart == nextMarker {
                lineStart = bodyStart
                lineEnd = nextMarker
            } else {
                var e = lineStart
                while e < nextMarker && buf[e] != 0x0A { e &+= 1 }
                lineEnd = e
            }
            var trimmedEnd = lineEnd
            while trimmedEnd > lineStart {
                let b = buf[trimmedEnd &- 1]
                if b == 0x22 || b == 0x2C || b == 0x29 || b == 0x20 || b == 0x09 { trimmedEnd &-= 1 } else { break }
            }
            var isASCII = true, k = lineStart
            while k < trimmedEnd { if buf[k] >= 0x80 { isASCII = false; break }; k &+= 1 }
            if !isASCII {
                let text = lineStart == bodyStart
                    ? String(decoding: UnsafeBufferPointer(rebasing: buf[marker..<trimmedEnd]), as: UTF8.self)
                    : "<CFRunLoopObserver" + String(decoding: UnsafeBufferPointer(rebasing: buf[lineStart..<trimmedEnd]), as: UTF8.self)
                if let observer = parseEntrySlow(text) { found.insert(observer) }
            } else if let parsed = parseEntryASCII(buf, start: lineStart, end: trimmedEnd) {
                let callout = String(decoding: UnsafeBufferPointer(rebasing: buf[parsed.calloutStart..<parsed.calloutEnd]), as: UTF8.self)
                let probe = CommitBoundaryObserver(order: parsed.order, callout: callout, activities: parsed.activities, dumpText: "")
                if !found.contains(probe) {
                    let dumpText = lineStart == bodyStart
                        ? String(decoding: UnsafeBufferPointer(rebasing: buf[marker..<trimmedEnd]), as: UTF8.self)
                        : "<CFRunLoopObserver" + String(decoding: UnsafeBufferPointer(rebasing: buf[lineStart..<trimmedEnd]), as: UTF8.self)
                    found.insert(CommitBoundaryObserver(order: parsed.order, callout: callout, activities: parsed.activities,
                                                        dumpText: dumpText))
                }
            }
            searchPos = nextMarker
        }
        return found
    }

    private static func parseEntryASCII(
        _ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int
    ) -> (order: Int, calloutStart: Int, calloutEnd: Int, activities: UInt?)? {
        var pos = start
        while let orderPos = findLiteral(in: buf, from: pos, limit: end, "order = ") {
            var p = orderPos &+ 8
            let neg = p < end && buf[p] == 0x2D
            if neg { p &+= 1 }
            let digitsStart = p
            while p < end && buf[p] >= 0x30 && buf[p] <= 0x39 { p &+= 1 }
            if p > digitsStart && matchLiteral(buf, at: p, limit: end, ", callout = ") {
                let cStart = p &+ 12
                var cEnd = cStart
                while cEnd < end {
                    let b = buf[cEnd]
                    if b == 0x20 || b == 0x28 || (b >= 0x09 && b <= 0x0D) { break }
                    cEnd &+= 1
                }
                if cEnd > cStart {
                    guard let order = parseSignedInt(buf, digitsStart: digitsStart, digitsEnd: p, negative: neg) else { return nil }
                    let activities = parsePrecedingActivities(buf, start: start, before: orderPos)
                    return (order, cStart, cEnd, activities)
                }
            }
            pos = orderPos &+ 1
        }
        return nil
    }

    private static func parsePrecedingActivities(_ buf: UnsafeBufferPointer<UInt8>, start: Int, before orderPos: Int) -> UInt? {
        var boundary = orderPos
        while boundary > start {
            let b = buf[boundary &- 1]
            if b == 0x7B || b == 0x7D { break }
            boundary &-= 1
        }
        var pos = boundary
        while let actPos = findLiteral(in: buf, from: pos, limit: orderPos, "activities = 0x") {
            var p = actPos &+ 15
            let hexStart = p
            while p < orderPos && isHex(buf[p]) { p &+= 1 }
            if p > hexStart && p < orderPos && buf[p] == 0x2C {
                return parseHexUInt(buf, start: hexStart, end: p)
            }
            pos = actPos &+ 1
        }
        return nil
    }

    private static func parseEntrySlow(_ text: String) -> CommitBoundaryObserver? {
        guard let regex = Self.observerRegex else { return nil }
        let trimmed = text.trimmingCharacters(in: Self.trimChars)
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        guard let match = regex.firstMatch(in: trimmed, range: range),
              let orderRange = Range(match.range(at: 2), in: trimmed),
              let calloutRange = Range(match.range(at: 3), in: trimmed),
              let order = Int(trimmed[orderRange]) else { return nil }
        let activities = Range(match.range(at: 1), in: trimmed).flatMap { UInt(trimmed[$0].dropFirst(2), radix: 16) }
        return CommitBoundaryObserver(order: order, callout: String(trimmed[calloutRange]), activities: activities, dumpText: trimmed)
    }

    @inline(__always)
    private static func isHex(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x46) || (b >= 0x61 && b <= 0x66)
    }

    @inline(__always)
    private static func parseHexUInt(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> UInt? {
        var value: UInt = 0
        var i = start
        while i < end {
            let b = buf[i]
            let digit: UInt = b <= 0x39 ? UInt(b &- 0x30) : (b <= 0x46 ? UInt(b &- 0x37) : UInt(b &- 0x57))
            let (shifted, overflow) = value.multipliedReportingOverflow(by: 16)
            if overflow { return nil }
            let (added, addOverflow) = shifted.addingReportingOverflow(digit)
            if addOverflow { return nil }
            value = added
            i &+= 1
        }
        return value
    }

    @inline(__always)
    private static func parseSignedInt(
        _ buf: UnsafeBufferPointer<UInt8>, digitsStart: Int, digitsEnd: Int, negative: Bool
    ) -> Int? {
        var acc = 0
        var i = digitsStart
        while i < digitsEnd {
            let digit = Int(buf[i] &- 0x30)
            let (mul, o1) = acc.multipliedReportingOverflow(by: 10)
            if o1 { return nil }
            let (next, o2) = negative ? mul.subtractingReportingOverflow(digit) : mul.addingReportingOverflow(digit)
            if o2 { return nil }
            acc = next
            i &+= 1
        }
        return acc
    }

    @inline(__always)
    private static func matchLiteral(_ buf: UnsafeBufferPointer<UInt8>, at pos: Int, limit: Int, _ lit: StaticString) -> Bool {
        let len = lit.utf8CodeUnitCount
        guard pos &+ len <= limit else { return false }
        let ptr = lit.utf8Start
        var i = 0
        while i < len { if buf[pos &+ i] != ptr[i] { return false }; i &+= 1 }
        return true
    }

    @inline(__always)
    private static func findLiteral(in buf: UnsafeBufferPointer<UInt8>, from start: Int, limit: Int, _ lit: StaticString) -> Int? {
        let len = lit.utf8CodeUnitCount
        guard len > 0, start &+ len <= limit else { return nil }
        let ptr = lit.utf8Start, first = ptr[0], lastStart = limit &- len
        var i = start
        while i <= lastStart {
            if buf[i] == first {
                var j = 1
                while j < len && buf[i &+ j] == ptr[j] { j &+= 1 }
                if j == len { return i }
            }
            i &+= 1
        }
        return nil
    }
}
