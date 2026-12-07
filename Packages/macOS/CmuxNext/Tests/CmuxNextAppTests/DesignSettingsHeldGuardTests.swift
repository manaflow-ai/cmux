import Foundation
import Testing

/// A test that writes `DesignSettings.shared` and leaves it changed leaks into whichever suite runs next, since
/// suites run in parallel in one process. Every test file that writes the settings sits in a suite marked
/// `.designSettingsHeld` (it holds the settings alone and restores them), or extends a suite that is.
@Suite struct DesignSettingsHeldGuardTests {
    /// The package's `Tests`, from this file's path.
    nonisolated static var tests: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    /// A write to a stored setting of `DesignSettings` through the usual names for it, the settings read from its source.
    nonisolated static func writer() throws -> NSRegularExpression {
        let source = try String(contentsOf: NativeTooltipGuardTests.sources
            .appendingPathComponent("CmuxNextDesign/DesignSettings.swift"), encoding: .utf8)
        let names = Set(source.matches(of: /(?m)^\s*public var (\w+)/).map { String($0.1) })
        #expect(names.count > 50)
        return try NSRegularExpression(
            pattern: #"\b(?:design|DesignSettings\.shared|settings|ds|d)\.(?:"# + names.sorted().joined(separator: "|") + #") *=[^=]"#)
    }

    @Test func everySuiteThatWritesTheSettingsHoldsThem() throws {
        let root = Self.tests.standardizedFileURL.path
        let enumerator = try #require(FileManager.default.enumerator(atPath: root))
        var files: [String: String] = [:]
        while let relative = enumerator.nextObject() as? String {
            guard relative.hasSuffix(".swift"), !relative.contains("TestSupport/") else { continue }
            files[relative] = try String(contentsOfFile: root + "/" + relative, encoding: .utf8)
        }
        #expect(files.count > 100, "found only \(files.count) test files under \(root)")
        let writer = try Self.writer()
        var offenders: [String] = []
        for (relative, source) in files.sorted(by: { $0.key < $1.key })
        where source.contains("DesignSettings.shared") && !relative.hasSuffix("DesignSettingsHeldGuardTests.swift") {
            let range = NSRange(source.startIndex..., in: source)
            guard writer.firstMatch(in: source, range: range) != nil else { continue }
            if source.contains("designSettingsHeld") { continue }
            // An extension file rides on the suite it extends.
            if let parent = source.firstMatch(of: /(?m)^extension (\w+)/)?.1,
               files.values.contains(where: { $0.contains("designSettingsHeld") && $0.contains("struct \(parent)") }) { continue }
            offenders.append(relative)
        }
        #expect(offenders.isEmpty, """
        These files write DesignSettings.shared outside a suite marked `.designSettingsHeld` \
        (import CmuxNextDesignTestSupport; @Suite(.designSettingsHeld)), so the change leaks into other suites:
        \(offenders.joined(separator: "\n"))
        """)
    }
}
