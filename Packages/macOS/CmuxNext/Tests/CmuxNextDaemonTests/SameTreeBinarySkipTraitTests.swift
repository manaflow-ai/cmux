import Foundation
import Testing

/// A suite that starts the same-tree cmux-tui (`BranchDaemonHarness.start()` or `.with`, `PinnedPageTests.withApp`, or a
/// `#require` of `RealBinary.url` / `SameTreeDaemonBinary.url`) carries an `.enabled(if:)` trait, as its siblings do.
/// The swift test job's broad pass names a tree path that is never a file, so the suites that need the binary skip
/// there ("needs the same-tree cmux-tui"); one without the trait failed its `#require` instead (run 48744656766:
/// `OneTreeRequestPerConnectTests`, `PaletteWorkspaceCloseTests`). Read from the test sources, so a new suite
/// without the trait is red here before it is red in the broad pass.
@Suite struct SameTreeBinarySkipTraitTests {
    static let testsRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    /// The calls that start the binary (or fail without it).
    static let binaryCalls = [
        "BranchDaemonHarness.start(", "BranchDaemonHarness.with ", "BranchDaemonHarness.with(", "PinnedPageTests.withApp",
        "#require(RealBinary.url)", "#require(SameTreeDaemonBinary.url)",
    ]

    static func startsTheBinary(_ text: String) -> Bool {
        binaryCalls.contains { text.contains($0) }
    }

    /// The test files (they declare an `@Test`) that start the binary and carry no `.enabled(if:)` trait.
    static func suitesWithoutTheTrait(under root: URL) -> [String] {
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" } ?? []
        return files.compactMap { url -> String? in
            guard let text = try? String(contentsOf: url, encoding: .utf8),
                  text.contains("@Test"),
                  startsTheBinary(text),
                  !text.contains(".enabled(if:")
            else { return nil }
            return url.path.replacingOccurrences(of: root.path + "/", with: "")
        }.sorted()
    }

    @Test func everySuiteThatStartsTheSameTreeBinarySkipsWithoutIt() {
        let found = Self.suitesWithoutTheTrait(under: Self.testsRoot)
        #expect(found.isEmpty, """
            these suites start the same-tree cmux-tui with no skip trait; add \
            `.enabled(if: RealBinary.isBranchBuild, "needs the same-tree cmux-tui (scripts/cmux-next/pin-cmux-tui.sh fetch)")` \
            (daemon tests) or `.enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui")` (app tests): \
            \(found.joined(separator: ", "))
            """)
    }

    /// The scan reads the tree it means to: the suites that already skip are found as users of the binary.
    @Test func theScanSeesTheSuitesThatAlreadySkip() throws {
        let sibling = try String(contentsOf: Self.testsRoot.appendingPathComponent("CmuxNextDaemonTests/BranchTeardownTests.swift"), encoding: .utf8)
        #expect(Self.startsTheBinary(sibling))
        #expect(sibling.contains(".enabled(if:"))
    }
}
