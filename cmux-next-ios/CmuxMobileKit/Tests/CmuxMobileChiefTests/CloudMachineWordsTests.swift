import Foundation
import Testing
@testable import CmuxMobileChief

/// Replays Rust's machine state words (cmux-cloud-machine `power::Word`, `statusWords` and `words`
/// of `schemas/cloud-machine-power/table.json`) against the phone's machine list: one word per
/// state on every surface. The phone said "Paused" and "Running" where the Mac's machine card said
/// "Asleep" and "Awake" (2026-12-01); a title that drifts from the table fails here.
@Suite struct CloudMachineWordsTests {
    private struct Table: Decodable {
        struct Word: Decodable {
            let id: String
            let english: String
        }
        let words: [Word]
        let statusWords: [String: String?]
    }

    private static func table() throws -> Table {
        var root = URL(fileURLWithPath: #filePath)
        let path = "schemas/cloud-machine-power/table.json"
        while !FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path) {
            let parent = root.deletingLastPathComponent()
            try #require(parent.path != root.path, "no \(path) above \(#filePath)")
            root = parent
        }
        return try JSONDecoder().decode(Table.self, from: Data(contentsOf: root.appendingPathComponent(path)))
    }

    @Test func everyStatusReadsAsTheTablesWord() throws {
        let table = try Self.table()
        let statuses: [CloudMachine.Status] = [.provisioning, .starting, .running, .pausing, .paused, .deleting, .failed]
        for status in statuses {
            let id = try #require(table.statusWords[status.rawValue] ?? nil, "the table has no word for \(status.rawValue)")
            let english = try #require(table.words.first { $0.id == id }?.english)
            #expect(cloudMachineStatusTitle(status) == english, "\(status.rawValue)")
        }
    }

    @Test func aPausedMachineIsAsleepNotPaused() {
        #expect(cloudMachineStatusTitle(.paused) == "Asleep")
        #expect(cloudMachineStatusTitle(.running) == "Awake")
        // A change under way still names the change beside its hourglass.
        #expect(cloudMachineChangeTitle(.pausing) == "Pausing")
    }
}
