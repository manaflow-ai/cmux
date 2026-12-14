#if os(iOS)
import Foundation
import SwiftUI
import Testing
@testable import CmuxMobileAgentChat

/// The iPhone app crashed (EXC_BREAKPOINT in `_swift_task_checkIsolatedSwift`, thread
/// `com.apple.SwiftUI.AsyncRenderer`, under `ViewListTransition.updateValue`) while a transcript
/// disclosure animated. `Transition` is a `@preconcurrency @MainActor` protocol, so under Swift 6 a
/// conformer's main-actor `body` gets a runtime isolation check, and SwiftUI's async renderer calls
/// `body(content:phase:)` off the main thread. A custom transition's `body` has to be `nonisolated`.
/// The compiler can't catch this (`@preconcurrency` makes the off-actor call only a warning), so
/// this scan of the sources does.
@Suite struct TransitionIsolationTests {
    /// Every custom `Transition` in the kit's sources (a `struct`, `enum`, `class` or `extension`
    /// conformance, generic or not) has its `body(content:phase:)` somewhere in the sources, in any
    /// file, and every such `body` is `nonisolated`.
    @Test func everyCustomTransitionBodyIsNonisolated() throws {
        let sources = URL(fileURLWithPath: CheckoutPath.of(#filePath))
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let texts = try Self.swiftFiles(under: sources)
        let scan = TransitionScan(files: texts)
        #expect(!scan.conformers.isEmpty, "found no custom Transition under \(sources.path); the scan is broken")
        #expect(scan.withoutBody.isEmpty, "a custom Transition whose body(content:phase:) the scan can't find: \(scan.withoutBody)")
        #expect(scan.isolatedBodies.isEmpty, "a custom Transition's body must be nonisolated: \(scan.isolatedBodies)")
    }

    /// The scan itself: it sees extension and generic conformances, and a body declared in another
    /// file than the conformance, and it flags a body that isn't nonisolated, even under a comment
    /// that says `nonisolated`.
    @Test func scanCoversEveryConformanceForm() {
        let scan = TransitionScan(files: [
            "A.swift": "struct Plain: Transition {\n    nonisolated func body(content: Content, phase: TransitionPhase) -> some View { content }\n}",
            "B.swift": "struct Wrapped<T: Equatable>: Transition {\n    func body(content: Content, phase: TransitionPhase) -> some View { content }\n}",
            "C.swift": "struct Split {}\nextension Split: Transition {}",
            "D.swift": "extension Split {\n    func body(content: Content, phase: TransitionPhase) -> some View { content }\n}",
            "E.swift": "struct Missing: View, Transition {}",
            "F.swift": "struct Commented: Transition {\n    /// Should be nonisolated. /* nonisolated */\n    @ViewBuilder func body(content: Content, phase: TransitionPhase) -> some View { content }\n}",
            "G.swift": "struct Attributed: Transition {\n    @ViewBuilder\n    nonisolated func body(content: Content, phase: TransitionPhase) -> some View { content }\n}",
        ])
        #expect(scan.conformers == ["Attributed", "Commented", "Missing", "Plain", "Split", "Wrapped"])
        #expect(scan.withoutBody == ["Missing"])
        #expect(scan.isolatedBodies == ["B.swift: Wrapped", "D.swift: Split", "F.swift: Commented"])
    }

    private static func swiftFiles(under root: URL) throws -> [String: String] {
        var out: [String: String] = [:]
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        while let file = files?.nextObject() as? URL {
            guard file.pathExtension == "swift" else { continue }
            out[file.path] = try String(contentsOf: file, encoding: .utf8)
        }
        return out
    }
}

/// A text scan of Swift sources for `Transition` conformances and their `body(content:phase:)`.
struct TransitionScan {
    /// Every type declared or extended with a `Transition` conformance.
    private(set) var conformers: [String] = []
    /// Conformers with no `body(content:phase:)` in any file.
    private(set) var withoutBody: [String] = []
    /// `file: Type` for each `body(content:phase:)` declared without `nonisolated`.
    private(set) var isolatedBodies: [String] = []

    init(files: [String: String]) {
        // `struct Name<...>: A, Transition, B {` and `extension Name: Transition where ... {`.
        let conformance = /(?:struct|enum|class|actor|extension)\s+([A-Za-z_][\w.]*)(?:<[^{]*?>)?\s*:[^{]*?\bTransition\b[^{]*\{/
        // A declaration that opens a type's scope, for finding which type a body belongs to.
        let scope = /(?:struct|enum|class|actor|extension)\s+([A-Za-z_][\w.]*)/
        let body = /func\s+body\s*\(\s*content\s*:[^)]*\bphase\s*:\s*TransitionPhase/
        var names = Set<String>()
        var owners = Set<String>()
        for (path, text) in files.sorted(by: { $0.key < $1.key }) {
            for match in text.matches(of: conformance) { names.insert(String(match.output.1)) }
            for match in text.matches(of: body) {
                let before = text[..<match.range.lowerBound]
                let owner = before.matches(of: scope).last.map { String($0.output.1) } ?? "?"
                owners.insert(owner)
                // The modifiers since the previous statement or brace, without comments and strings.
                let start = before.lastIndex(where: { "{};".contains($0) }).map { before.index(after: $0) } ?? before.startIndex
                let modifiers = String(before[start...])
                    .replacing(/\/\*[\s\S]*?\*\//, with: " ")
                    .replacing(/\/\/[^\n]*/, with: " ")
                    .replacing(/"[^"\n]*"/, with: " ")
                if !modifiers.contains(/\bnonisolated\b/) {
                    isolatedBodies.append("\(URL(fileURLWithPath: path).lastPathComponent): \(owner)")
                }
            }
        }
        conformers = names.sorted()
        withoutBody = conformers.filter { !owners.contains($0) }
        isolatedBodies.sort()
    }
}
#endif
