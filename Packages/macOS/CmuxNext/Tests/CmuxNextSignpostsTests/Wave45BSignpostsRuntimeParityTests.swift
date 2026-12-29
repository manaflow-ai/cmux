import CoreFoundation
import Foundation
import Testing
@testable import CmuxNextSignposts

@Suite("Wave45B Signposts Runtime Parity")
nonisolated struct Wave45BSignpostsRuntimeParityTests {
    private static let refRegex = try? NSRegularExpression(
        pattern: #"(?:activities = (0x[0-9a-fA-F]+),[^{}]*?)?order = (-?\d+), callout = ([^\s(]+)"#
    )

    private static func refObservers(in description: String) -> [CommitBoundaryObserver] {
        guard let regex = refRegex else { return [] }
        var found: Set<CommitBoundaryObserver> = []
        for entry in description.components(separatedBy: "<CFRunLoopObserver").dropFirst() {
            let text = "<CFRunLoopObserver" + (entry.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? entry)
            let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: "\",) \t"))
            let range = NSRange(trimmed.startIndex..., in: trimmed)
            guard let match = regex.firstMatch(in: trimmed, range: range),
                  let orderRange = Range(match.range(at: 2), in: trimmed),
                  let calloutRange = Range(match.range(at: 3), in: trimmed),
                  let order = Int(trimmed[orderRange]) else { continue }
            let activities = Range(match.range(at: 1), in: trimmed).flatMap { UInt(trimmed[$0].dropFirst(2), radix: 16) }
            found.insert(CommitBoundaryObserver(order: order, callout: String(trimmed[calloutRange]), activities: activities,
                                                dumpText: trimmed))
        }
        return found.sorted()
    }

    @Test func auditParserParityAcrossSyntheticAndEdgeDumps() {
        let singleEntries = [
            "<CFRunLoopObserver 0x100 [0x1]{valid = Yes, activities = 0xa0, repeats = Yes, order = 2000000, callout = _ZN2CA11Transaction17observer_callbackEP19__CFRunLoopObservermPv (0x18a), context = <CFRunLoopObserver context 0x0>}\",",
            "<CFRunLoopObserver 0x101 [0x1]{valid = Yes, activities = 0x1, repeats = Yes, order = -2147483647, callout = _wrapRunLoopWithAutoreleasePoolHandler (0x18b)} )",
            "<CFRunLoopObserver 0x102 [0x1]{valid = Yes, order = 0, callout = noActivitiesCallout (0x1)}",
            "<CFRunLoopObserver 0x103 [0x1]{activities = 0x20, nested = {}, order = 100, callout = afterBraces (0x2)}",
            "<CFRunLoopObserver 0x104 [0x1]{activities = 0xFF, repeats = No, order = 9223372036854775807, callout = maxInt (0x3)}",
            "<CFRunLoopObserver 0x105 [0x1]{activities = 0x20, order = -9223372036854775808, callout = minInt (0x4)}",
            "<CFRunLoopObserver 0x106 [0x1]{activities = 0x20, order = 999999999999999999999999, callout = overflowInt (0x5)}",
            "<CFRunLoopObserver 0x107 [0x1]{activities = 0xffffffffffffffffffff, order = 5, callout = overflowHex (0x6)}",
            "<CFRunLoopObserver 0x108 [0x1]{activities = 0xa0, order = 42, callout = café_callout (0x7)}",
            "<CFRunLoopObserver\n{activities = 0x20, order = 7, callout = afterLeadingNewline (0x8)}",
            "<CFRunLoopObserver\n\n",
            "<CFRunLoopObserver 0x109 [0x1]{valid = No, order = abc, callout = badOrder (0x9)}",
            "<CFRunLoopObserver 0x10a [0x1]{activities = 0x20, order = 10, callout = (0xa)}",
            "<CFRunLoopObserver 0x10b [0x1]{activities = 0x10, activities = 0x20, order = 11, callout = twoActs (0xb)}",
            "<CFRunLoopObserver 0x10c [0x1]{order = 12, callout = firstOne (0xc), order = 13, callout = secondOne (0xd)}",
        ]
        for entry in singleEntries {
            let expected = Self.refObservers(in: entry)
            let actual = CommitBoundaryAudit(description: entry).observers
            #expect(actual == expected)
            #expect(actual.map(\.dumpText) == expected.map(\.dumpText))
        }

        // Multi-mode realistic run loop dumps with duplicates across 6 modes
        var bigParts: [String] = ["<CFRunLoop 0x60000000 [0x1ff]{wakeup port = 0x103, stopped = false, ignoreWakeUps = true,"]
        for mode in 0..<6 {
            bigParts.append("    mode \(mode) observers = (")
            for idx in 0..<30 {
                let order = (idx - 5) * 100_000
                let act = String(format: "0x%x", (idx % 3 == 0) ? 0xa0 : 0x20)
                bigParts.append("        \"<CFRunLoopObserver 0x\(mode)\(idx) [0x1]{valid = Yes, activities = \(act), repeats = Yes, order = \(order), callout = observer_\(idx) (0x1800\(idx)), context = <CFRunLoopObserver context 0x0>}\",")
            }
            bigParts.append("    )")
        }
        let bigDump = bigParts.joined(separator: "\n")
        let expectedBig = Self.refObservers(in: bigDump)
        let actualBig = CommitBoundaryAudit(description: bigDump).observers
        #expect(actualBig.count == 30)
        #expect(actualBig == expectedBig)
        #expect(actualBig.map(\.dumpText) == expectedBig.map(\.dumpText))
    }

    @MainActor
    @Test func liveMainRunLoopDumpParity() {
        let dump = CFCopyDescription(CFRunLoopGetMain()) as String
        let expected = Self.refObservers(in: dump)
        let actual = CommitBoundaryAudit(description: dump).observers
        #expect(actual == expected)
        #expect(actual.map(\.dumpText) == expected.map(\.dumpText))
    }
}
