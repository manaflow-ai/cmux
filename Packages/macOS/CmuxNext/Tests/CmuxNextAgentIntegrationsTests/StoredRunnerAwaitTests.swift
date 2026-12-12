import Foundation
import Testing

/// A main-actor page that awaits its stored CLI runner (`runCLI`, injected through `init`) directly can
/// resume off the main actor on the shipping Swift 6.2 toolchains, and its next main-actor access traps
/// (#54632; Settings > Cloud > Billing & Usage signed out, 2026-12-10). Every such await goes through
/// `awaitConcurrently` (CmuxNextCompat), which brings the caller back. This reads the page modules' sources
/// so a new page cannot ship the direct await again.
struct StoredRunnerAwaitTests {
    static let modules = ["CmuxNextAgentIntegrations", "CmuxNextPages", "CmuxNextApps"]

    static func sources() -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources")
    }

    @Test func everyStoredRunnerAwaitGoesThroughAwaitConcurrently() throws {
        var direct: [String] = []
        var scanned = 0
        for module in Self.modules {
            let root = Self.sources().appendingPathComponent(module)
            guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { continue }
            for case let file as URL in files where file.pathExtension == "swift" {
                let text = try String(contentsOf: file, encoding: .utf8)
                // Only files that store an injected runner; a local helper method named runCLI is fine.
                guard text.contains("let runCLI:") else { continue }
                scanned += 1
                for (index, line) in text.components(separatedBy: "\n").enumerated()
                where line.contains("await runCLI(") && !line.contains("awaitConcurrently(") {
                    direct.append("\(module)/\(file.lastPathComponent):\(index + 1)")
                }
            }
        }
        #expect(scanned > 0, "no page stores a runCLI; the scan is reading the wrong folder")
        #expect(direct.isEmpty, "await the stored runner through awaitConcurrently { }: \(direct)")
    }
}
