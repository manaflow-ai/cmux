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
    /// Every custom `Transition` in the kit's sources declares its `body` `nonisolated`, so a new one
    /// can't bring the crash back in another file.
    @Test func everyCustomTransitionBodyIsNonisolated() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let conformance = try Regex(#"(struct|enum|class)\s+\w+\s*:[^{]*\bTransition\b[^{]*\{"#)
        var checked = 0
        var offenders: [String] = []
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
        while let file = files?.nextObject() as? URL {
            guard file.pathExtension == "swift" else { continue }
            let text = try String(contentsOf: file, encoding: .utf8)
            for match in text.matches(of: conformance) {
                checked += 1
                let rest = text[match.range.upperBound...]
                guard let body = rest.range(of: "func body(content:") else { continue }
                let line = rest[..<body.lowerBound].split(separator: "\n", omittingEmptySubsequences: false).last ?? ""
                if !line.contains("nonisolated") {
                    offenders.append("\(file.lastPathComponent): \(text[match.range].prefix(60))")
                }
            }
        }
        #expect(checked > 0, "found no custom Transition under \(sources.path); the scan is broken")
        #expect(offenders.isEmpty, "a custom Transition's body must be nonisolated: \(offenders)")
    }
}
#endif
