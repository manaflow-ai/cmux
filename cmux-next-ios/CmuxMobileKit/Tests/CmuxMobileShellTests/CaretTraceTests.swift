#if os(iOS) && DEBUG  // The caret trace exists only in DEBUG and Demo builds of the iPhone app.
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileShell

/// The Caret Trace switch (`debug.caretTrace`) and what it writes: Chief's caret seen about 34 pt
/// above the composer on a phone and in no simulator (2026-12-06), recorded to a rolling file in
/// the app's container while the switch is on.
@Suite struct CaretTraceTests {
    private func scratch() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("caret-trace-tests-\(UUID().uuidString)", isDirectory: true)
    }

    private func lines(_ url: URL) throws -> [String] {
        try String(contentsOf: url, encoding: .utf8).split(separator: "\n").map(String.init)
    }

    /// Settings > Developer > Switches lists it, and it records nothing until someone turns it on.
    @Test func theSwitchIsListedAndOffByDefault() throws {
        let entry = try #require(DevSwitches.named("debug.caretTrace"))
        #expect(entry == .debugCaretTrace)
        #expect(entry.title == "Caret Trace")
        #expect(entry.defaultValue == "off")
        #expect(entry.options.map(\.value) == ["off", "on"])
        #expect(DevSwitches.all.filter { $0.name == "debug.caretTrace" }.count == 1)

        let suite = "cmuxMobile.tests.caretTrace.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(!CaretTrace.isOn(defaults))
        #expect(DevSwitches.apply(.set(name: "debug.caretTrace", value: "on"), to: defaults) == .set(name: "debug.caretTrace", value: "on"))
        #expect(CaretTrace.isOn(defaults))
        defaults.set("maybe", forKey: entry.key)
        #expect(!CaretTrace.isOn(defaults), "an unknown value is the default")
        DevSwitches.apply(.reset(name: "debug.caretTrace"), to: defaults)
        #expect(!CaretTrace.isOn(defaults))
    }

    /// Its file is a rolling file in the app's Documents, about 2 MB a file, three files.
    @Test @MainActor func theFileIsInDocumentsAndRollsAtAboutTwoMegabytes() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        // Paths, not URLs: the folder's URL ends in `/`, a URL built from a missing path does not.
        #expect(CaretTrace.directory.standardizedFileURL.path == documents.appendingPathComponent("caret-trace").standardizedFileURL.path)
        #expect((1_000_000...2_100_000).contains(CaretTrace.fileCap))
        #expect(CaretTrace.keptFiles == 3)
    }

    /// Lines go in in order; a line that would pass the cap moves the file to `.1` (and `.1` to
    /// `.2`), and the oldest file goes once `kept` are there.
    @Test func theFileAppendsRollsAtTheCapAndKeepsThreeFiles() async throws {
        let directory = scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = RollingTraceFile(directory: directory, name: "caret-trace", cap: 100, kept: 3)
        // 25 bytes a line with its newline: four lines fill a file of 100.
        func line(_ index: Int) -> String { String(format: "line %02d ", index) + String(repeating: "x", count: 16) }

        for index in 0..<4 { await file.append(line(index)) }
        #expect(try lines(file.url(0)) == (0..<4).map(line))
        #expect(!FileManager.default.fileExists(atPath: file.url(1).path), "a file at its cap has not rolled yet")

        for index in 4..<10 { await file.append(line(index)) }
        #expect(try lines(file.url(0)) == (8..<10).map(line))
        #expect(try lines(file.url(1)) == (4..<8).map(line))
        #expect(try lines(file.url(2)) == (0..<4).map(line))

        for index in 10..<14 { await file.append(line(index)) }
        #expect(try lines(file.url(0)) == (12..<14).map(line))
        #expect(try lines(file.url(1)) == (8..<12).map(line))
        #expect(try lines(file.url(2)) == (4..<8).map(line), "the oldest file went")
        #expect(!FileManager.default.fileExists(atPath: file.url(3).path))
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        #expect(names == ["caret-trace.1.txt", "caret-trace.2.txt", "caret-trace.txt"])
        #expect(try Data(contentsOf: file.url(1)).count == 100)
        await file.close()
    }

    /// A later launch (a new writer) appends to the file the last one left, and counts what is
    /// already there toward the cap: the trace from before a relaunch stays.
    @Test func aNewWriterAppendsToTheFileALaunchLeft() async throws {
        let directory = scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = RollingTraceFile(directory: directory, name: "caret-trace", cap: 60, kept: 2)
        await first.append("before the relaunch")
        await first.close()

        let second = RollingTraceFile(directory: directory, name: "caret-trace", cap: 60, kept: 2)
        await second.append("after the relaunch")
        #expect(try lines(second.url(0)) == ["before the relaunch", "after the relaunch"])
        await second.append("this line takes the file past sixty bytes")
        #expect(try lines(second.url(0)) == ["this line takes the file past sixty bytes"])
        #expect(try lines(second.url(1)) == ["before the relaunch", "after the relaunch"])
        await second.close()
    }

    /// A line longer than the cap still goes in, alone in its file.
    @Test func aLineLongerThanTheCapIsKept() async throws {
        let directory = scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = RollingTraceFile(directory: directory, name: "caret-trace", cap: 10, kept: 2)
        let long = String(repeating: "y", count: 40)
        await file.append(long)
        await file.append("short")
        #expect(try lines(file.url(0)) == ["short"])
        #expect(try lines(file.url(1)) == [long])
        await file.close()
    }

    /// A frame is written only when the caret, the field or the keyboard moved: not for the caret's
    /// blink, the clock, or readings that are not geometry.
    @Test func aFrameIsWrittenOnlyWhenTheGeometryMoves() {
        let line = "win=402x874 field=conversation.composer.text fy=700.00 fb=740.00 kb=520.00 dg=520.00 "
            + "cr=710.00,730.00,24.00,1.00 crn=1 crk=UITextCursorView crp=UITextSelectionView crm=710.00,730.00,24.00 "
            + "vis=702.00,738.00 gl=696.00,744.00 tvo=0.00 tvc=36.00 tvh=36.00 tvs=0 sel=3,0 tl=3 ln=1 lp=20.000,0.000 "
            + "cv=690.00,750.00 cc=680.00,760.00"
        let geometry = CaretTrace.geometry(of: line)
        #expect(geometry == "win=402x874 field=conversation.composer.text kb=520.00 dg=520.00 cr=710.00,730.00,24.00 "
            + "crm=710.00,730.00,24.00 vis=702.00,738.00 gl=696.00,744.00 tvo=0.00 sel=3,0 ln=1")

        // The caret's blink and readings that are not geometry: the same line in the file.
        for (from, to) in [("24.00,1.00", "24.00,0.00"), ("crn=1", "crn=2"), ("tvc=36.00", "tvc=37.00"), ("tl=3", "tl=4"),
                           ("cv=690.00", "cv=691.00"), ("fy=700.00", "fy=701.00")] {
            #expect(CaretTrace.geometry(of: line.replacing(from, with: to)) == geometry, "\(from) -> \(to)")
        }
        // The drawn caret 34 pt up, and every other geometry token: a new line.
        for (from, to) in [("cr=710.00,730.00", "cr=676.00,696.00"), ("24.00,1.00", "30.00,1.00"),
                           ("crm=710.00", "crm=676.00"), ("vis=702.00", "vis=668.00"), ("gl=696.00", "gl=662.00"),
                           ("sel=3,0", "sel=4,0"), ("kb=520.00", "kb=874.00"), ("dg=520.00", "dg=874.00"),
                           ("ln=1", "ln=2"), ("tvo=0.00", "tvo=20.00"), ("win=402x874", "win=874x402"),
                           ("field=conversation.composer.text", "field=chat.composer.field")] {
            #expect(CaretTrace.geometry(of: line.replacing(from, with: to)) != geometry, "\(from) -> \(to)")
        }
        // No caret drawn, then one: a new line.
        #expect(CaretTrace.geometry(of: line.replacing("cr=710.00,730.00,24.00,1.00 crn=1", with: "cr=- crn=0")) != geometry)
    }
}
#endif
