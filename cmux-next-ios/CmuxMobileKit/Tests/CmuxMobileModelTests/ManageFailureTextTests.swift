import Foundation
import Testing
@testable import CmuxMobileModel

/// The Mac-refusal alert titles and the Stop All Agents toast come from the Model catalog. They
/// were English literals: a German phone read "Couldn't rename cmux" over a German alert.
@Suite struct ManageFailureTextTests {
    @Test func englishIsUnchanged() {
        #expect(ManageFailureText.rename("cmux") == "Couldn't rename cmux")
        #expect(ManageFailureText.moveToGroup("cmux", group: "Infra") == "Couldn't move cmux to Infra")
        #expect(ManageFailureText.removeFromGroup("cmux") == "Couldn't remove cmux from its group")
        #expect(ManageFailureText.merge("a", into: "b") == "Couldn't merge a into b")
        #expect(ManageFailureText.pin("cmux", pinned: false) == "Couldn't unpin cmux")
        #expect(ManageFailureText.mark("cmux", unread: true) == "Couldn't mark cmux as unread")
        #expect(ManageFailureText.sortWorkspaces == "Couldn't sort the workspaces")
        #expect(ManageFailureText.stopped(1) == "Stopped 1 agent.")
        #expect(ManageFailureText.stopped(3) == "Stopped 3 agents.")
        #expect(ManageFailureText.keptRunning(1) == "1 started on the Mac keeps running: stop it on the Mac.")
        #expect(ManageFailureText.couldNotStop(2) == "Couldn't stop 2.")
    }

    /// No refusal title in the Model's sources is a literal again: each reads ManageFailureText.
    @Test func noLiteralFailureTitlesInModelSources() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CmuxMobileModel")
        let files = try FileManager.default.contentsOfDirectory(atPath: sources.path)
            .filter { $0.hasSuffix(".swift") && $0 != "ManageFailureText.swift" }
        #expect(!files.isEmpty)
        for file in files {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            for line in text.split(separator: "\n") where line.contains("\"Couldn't ") {
                // A literal is fine only inside a catalog lookup, or in a comment.
                let trimmed = line.drop { $0 == " " }
                #expect(trimmed.hasPrefix("//") || line.contains("String(localized:") || line.contains("defaultValue:"),
                        "\(file): \(line)")
            }
        }
    }

    #if os(iOS)
    /// The catalog is compiled only in the Apple build; Linux reads the English defaults above.
    @Test func germanComesFromTheCatalog() throws {
        let path = try #require(Bundle.module.path(forResource: "de", ofType: "lproj"))
        let german = try #require(Bundle(path: path))
        func de(_ key: String) -> String { german.localizedString(forKey: key, value: "-", table: nil) }
        #expect(de("mobile.manage.failure.rename") == "%@ konnte nicht umbenannt werden")
        #expect(de("mobile.manage.failure.merge") == "%1$@ konnte nicht mit %2$@ zusammengeführt werden")
        #expect(de("mobile.agents.stopAll.stopped.one") == "1 Agent gestoppt.")
    }
    #endif
}
