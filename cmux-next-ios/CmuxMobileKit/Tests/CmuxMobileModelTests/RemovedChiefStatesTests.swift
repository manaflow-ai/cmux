import Foundation
import Testing

/// Detector for the Chief states Aziz removed in his I37 review (2026-12-03): the "Chief Is Off"
/// card ("i hate this, remove it completely"; "chief should always be turned on"), the
/// "Couldn't reach Cloud Chief. Check your connection." banner ("don't show it ever") and the
/// Message Chief sheet ("remove it"). No string or view of theirs may come back in the iPhone
/// app's sources (the kit and the app target). Comments are skipped, as in
/// ``NoRawTimeoutCopyTests``.
@Suite struct RemovedChiefStatesTests {
    /// Copy and accessibility ids only those states had.
    static let bannedLiterals = [
        "Chief Is Off",
        "doesn't answer messages until you turn it on",
        "couldn't be turned on",
        "Chief isn't available on this account",
        "Couldn't reach Cloud Chief",
        "home.chief.off",
        "home.chief.turnOn",
        "home.chief.retry",
        "chief.messageAbout.",
    ]

    /// The views and the model only those states had.
    static let bannedCode = [
        "ChiefOffCardView", "ChiefOffCard.", "ChiefOffCard?", "ChiefMessageAboutSheet", "offCard", "turnOnRefusal",
    ]

    /// `CmuxMobileKit/Sources` and the app target (`cmux-next-ios/App`).
    static var roots: [URL] {
        let kit = NoRawTimeoutCopyTests.sources
        return [kit, kit.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("App")]
    }

    static func swiftFiles(under root: URL) throws -> [URL] {
        try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
    }

    /// A line's code with its `//` comment dropped (`///` and `/* */` lines are skipped whole).
    static func code(of line: String) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("//") || trimmed.hasPrefix("*") || trimmed.hasPrefix("/*") { return "" }
        guard let range = line.range(of: " //") else { return line }
        return String(line[..<range.lowerBound])
    }

    @Test func noRemovedChiefStateIsInTheSources() throws {
        var hits: [String] = []
        var count = 0
        for root in Self.roots {
            let files = try Self.swiftFiles(under: root)
            count += files.count
            for file in files {
                let name = file.lastPathComponent
                if name == "ChiefOffCardView.swift" || name == "ChiefOffCard.swift" || name == "ChiefMessageAboutSheet.swift" {
                    hits.append("\(name): the file is back")
                }
                let text = try String(contentsOf: file, encoding: .utf8)
                for (number, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                    let where_ = "\(name):\(number + 1)"
                    for literal in NoRawTimeoutCopyTests.literals(in: String(line)) {
                        // Case-sensitive: "Chief is offline." (the Mac Chief's own line) is not the card.
                        if let banned = Self.bannedLiterals.first(where: { literal.contains($0) }) {
                            hits.append("\(where_): \"\(banned)\"")
                        }
                    }
                    let code = Self.code(of: String(line))
                    if let banned = Self.bannedCode.first(where: { code.contains($0) }) {
                        hits.append("\(where_): \(banned)")
                    }
                }
            }
        }
        #expect(count > 100, "found the sources at \(Self.roots.map(\.path))")
        #expect(hits.isEmpty, "a removed Chief state is back (I37):\n\(hits.joined(separator: "\n"))")
    }

    /// Message Chief and Mention in Chief… open the Chief's own message box; no sheet of their own.
    @Test func messageChiefHasNoSheetOfItsOwn() throws {
        let kit = NoRawTimeoutCopyTests.sources
        let root = try String(contentsOf: kit.appendingPathComponent("CmuxMobileShell/RootView.swift"), encoding: .utf8)
        #expect(!root.contains("messagingChief"))
        #expect(!root.contains("navigationTitle(\"Message Chief\")"))
        let shell = try String(contentsOf: kit.appendingPathComponent("CmuxMobileShell/ShellModel.swift"), encoding: .utf8)
        #expect(shell.contains("func messageChief(about subject: ChiefMessageAbout)"))
        #expect(shell.contains("func messageChief(text: String)"))
    }

    /// The Mac Chief's "Chief is offline." stays: only the card's exact copy is banned.
    @Test func theMacChiefsOfflineLineIsNotTheCard() {
        let line = #"String(localized: "mobile.chief.offline", defaultValue: "Chief is offline.", bundle: .module)"#
        let hits = NoRawTimeoutCopyTests.literals(in: line).filter { literal in Self.bannedLiterals.contains { literal.contains($0) } }
        #expect(hits.isEmpty)
        #expect(NoRawTimeoutCopyTests.literals(in: #"Text("Chief Is Off")"#).contains { $0.contains("Chief Is Off") })
    }

    @Test func theScannerDropsComments() {
        #expect(Self.code(of: "    let a = offCard // was offCard") == "    let a = offCard")
        #expect(Self.code(of: "    /// the old ChiefOffCardView").isEmpty)
        #expect(Self.code(of: "    x() // ChiefOffCardView") == "    x()")
    }
}
