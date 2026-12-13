import Foundation
import Testing
@testable import CmuxMobileLive

/// `WorkspaceRawRows`: the Mac's rows a delta named last stay in memory, the rest wait in a file.
@Suite struct WorkspaceRawRowsTests {
    private static func folder() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "raw-rows-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    private static func row(_ index: Int, title: String = "t") -> [String: Any] {
        ["id": index, "key": "w\(index)", "name": "ws \(index)", "pinned": index % 2 == 0, "ratio": 0.5,
         "screens": [["id": index, "panes": [["id": index, "tabs": [["surface": index, "title": title, "cwd": NSNull()]]]]]]]
    }

    private static func rows(_ count: Int) -> [(key: String, value: [String: Any])] {
        (1...count).map { ("w\($0)", row($0)) }
    }

    private static func same(_ a: [String: Any], _ b: [String: Any]) -> Bool {
        NSDictionary(dictionary: a).isEqual(to: b)
    }

    @Test func aListNoLongerThanTheLimitMakesNoFile() throws {
        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let rows = WorkspaceRawRows(limit: 10, directory: folder, busySeconds: 0)
        rows.reset(Self.rows(10))
        #expect(rows.counts.memory == 10)
        #expect(rows.counts.disk == 0)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func rowsPastTheLimitWaitOnDiskAndComeBackAsTheyWere() throws {
        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let rows = WorkspaceRawRows(limit: 8, directory: folder, busySeconds: 0)
        rows.reset(Self.rows(100))
        #expect(rows.counts.memory == 8)
        #expect(rows.counts.disk == 92)
        for index in stride(from: 100, through: 1, by: -1) {
            let value = try rows.value("w\(index)")
            #expect(Self.same(value, Self.row(index)), "row \(index)")
            #expect(value["id"] as? Int == index)
            #expect(value["pinned"] as? Bool == (index % 2 == 0))
        }
        #expect(rows.counts.memory <= 8)
        // A row read back is counted once, in memory, though the file still holds it.
        #expect(rows.counts.memory + rows.counts.disk == 100)
    }

    @Test func aRowChangedWhileInMemoryKeepsItsChangeOnDisk() throws {
        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let rows = WorkspaceRawRows(limit: 4, directory: folder, busySeconds: 0)
        rows.reset(Self.rows(40))
        rows.set(Self.row(30, title: "changed"), for: "w30")
        // Enough other rows to push it out of memory.
        for index in 1...20 { _ = try rows.value("w\(index)") }
        let back = try rows.value("w30")
        #expect(Self.same(back, Self.row(30, title: "changed")))
        rows.remove("w30")
        #expect(throws: WorkspaceRawRows.Lost.self) { _ = try rows.value("w30") }
        rows.set(Self.row(41), for: "w41")
        let added = try rows.value("w41")
        #expect(Self.same(added, Self.row(41)))
    }

    @Test func aRowTheFileCannotGiveBackIsLost() throws {
        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        // The append-only file: a database keeps pages in memory, and may still answer from them.
        let rows = WorkspaceRawRows(limit: 2, directory: folder, busySeconds: 0, disk: .file)
        rows.reset(Self.rows(10))
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            try FileHandle(forWritingTo: file).truncate(atOffset: 0)
        }
        let held = try rows.value("w1")
        #expect(Self.same(held, Self.row(1)))
        #expect(throws: WorkspaceRawRows.Lost.self) { _ = try rows.value("w9") }
        // A whole list from the Mac starts over.
        rows.reset(Self.rows(10))
        let again = try rows.value("w9")
        #expect(Self.same(again, Self.row(9)))
    }

    @Test func aFileWrittenOverManyTimesIsWrittenAfresh() throws {
        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        guard let file = WorkspaceRowFile(directory: folder) else {
            Issue.record("no file")
            return
        }
        let big = Data(repeating: 0x61, count: 200_000)
        #expect(file.write([("a", big), ("b", Data("kept".utf8))]))
        for round in 0..<40 {
            #expect(file.write([("a", big + Data([UInt8(round)]))]))
        }
        // 40 records of 200 KB were left behind; the file holds little more than the two live ones.
        #expect(file.count == 2)
        #expect(file.bytes < 3 * 200_000 + WorkspaceRowFile.slack)
        #expect(file.read("b") == Data("kept".utf8))
        #expect(file.read("a") == big + Data([39]))
        file.remove("a")
        file.remove("b")
        #expect(file.bytes == 0)
    }

    private final class Clock {
        var time: TimeInterval = 100
    }

    @Test func rowsInUseStayInMemoryUntilTheyGoQuiet() throws {
        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let clock = Clock()
        let rows = WorkspaceRawRows(limit: 4, directory: folder, busySeconds: 10, now: { clock.time })
        rows.reset(Self.rows(60))
        #expect(rows.counts.memory == 4)
        // Twenty working rows, each named again and again: they stay, and nothing is read twice.
        for round in 0..<3 {
            for index in 10..<30 { rows.set(Self.row(index, title: "r\(round)"), for: "w\(index)") }
            clock.time += 1
        }
        #expect(rows.counts.memory == 20)
        #expect(rows.counts.memory + rows.counts.disk == 60)
        // Quiet for longer than the hold: the next row used sends them to disk, changes kept.
        clock.time += 11
        _ = try rows.value("w50")
        #expect(rows.counts.memory <= 4)
        let back = try rows.value("w12")
        #expect(Self.same(back, Self.row(12, title: "r2")))
    }

    @Test func busyRowsNeverPassEightTimesTheLimit() throws {
        let folder = Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let clock = Clock()
        let rows = WorkspaceRawRows(limit: 4, directory: folder, busySeconds: 10, now: { clock.time })
        rows.reset(Self.rows(200))
        for index in 5...200 {
            _ = try rows.value("w\(index)")
            #expect(rows.counts.memory <= 4 * WorkspaceRawRows.busyRoom)
        }
        #expect(rows.counts.memory + rows.counts.disk == 200)
        let first = try rows.value("w5")
        #expect(Self.same(first, Self.row(5)))
    }
}
